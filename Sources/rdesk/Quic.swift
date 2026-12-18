import CryptoKit
import QuartzCore
import Foundation
import Network
import Security

// QUIC: the same framed messages as over TCP, on one reliable stream, plus small video updates
// in QUIC datagrams, which are never resent: a lost one costs a fresh copy of one strip, not
// a stall of everything behind it.
//
// QUIC always uses TLS 1.3, which in Apple's stack will not take a pre-shared key, so each side
// shows a certificate instead. Both certificates hold the same public key, worked out from the
// network key, and each side accepts the other only if its key is that one: only Macs that
// know the network key get in, in either direction.

enum Quic {
    static let alpn = "rdesk"

    private static var cache: (key: Data, identity: sec_identity_t, publicKey: Data)?
    private static let lock = NSLock()

    /// The identity (self-signed certificate and private key) for this network, and its public key.
    static func identity(for key: Data) -> (sec_identity_t, Data)? {
        lock.lock(); defer { lock.unlock() }
        if let c = cache, c.key == key { return (c.identity, c.publicKey) }
        let seed = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key),
                                          info: Data("rdesk quic identity".utf8), outputByteCount: 32)
        guard let priv = try? P256.Signing.PrivateKey(rawRepresentation: seed.withUnsafeBytes { Data($0) }),
              let cert = certificate(priv),
              let secKey = SecKeyCreateWithData(priv.x963Representation as CFData, [
                  kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
              ] as CFDictionary, nil),
              let identity = makeIdentity(cert, secKey),
              let id = sec_identity_create(identity) else { return nil }
        cache = (key, id, priv.publicKey.x963Representation)
        return (id, priv.publicKey.x963Representation)
    }

    /// SecIdentityCreate makes an identity from a certificate and a key held in memory. It is
    /// exported but not in the headers; the public way goes through the keychain.
    private static func makeIdentity(_ cert: SecCertificate, _ key: SecKey) -> SecIdentity? {
        typealias Create = @convention(c) (CFAllocator?, SecCertificate, SecKey) -> Unmanaged<SecIdentity>?
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SecIdentityCreate") else { return nil }
        return unsafeBitCast(sym, to: Create.self)(nil, cert, key)?.takeRetainedValue()
    }

    /// A minimal self-signed X.509 certificate for the key. Nothing checks its names or dates:
    /// only the public key in it matters.
    private static func certificate(_ priv: P256.Signing.PrivateKey) -> SecCertificate? {
        func tlv(_ tag: UInt8, _ body: Data) -> Data {
            var d = Data([tag])
            let n = body.count
            if n < 128 { d.append(UInt8(n)) } else if n < 256 { d += [0x81, UInt8(n)] } else { d += [0x82, UInt8(n >> 8), UInt8(n & 0xff)] }
            return d + body
        }
        func seq(_ parts: Data...) -> Data { tlv(0x30, parts.reduce(Data(), +)) }
        func oid(_ b: [UInt8]) -> Data { tlv(0x06, Data(b)) }
        let ecdsaSHA256 = seq(oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]))
        let name = seq(tlv(0x31, seq(oid([0x55, 0x04, 0x03]), tlv(0x0c, Data("rdesk".utf8)))))
        let tbs = seq(
            tlv(0xa0, tlv(0x02, Data([2]))),   // version 3
            tlv(0x02, Data([1])),              // serial
            ecdsaSHA256, name,
            seq(tlv(0x17, Data("250101000000Z".utf8)), tlv(0x18, Data("99991231235959Z".utf8))),
            name,
            seq(seq(oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]), oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07])),
                tlv(0x03, Data([0]) + priv.publicKey.x963Representation)))
        guard let sig = try? priv.signature(for: tbs).derRepresentation else { return nil }
        return SecCertificateCreateWithData(nil, seq(tbs, ecdsaSHA256, tlv(0x03, Data([0]) + sig)) as CFData)
    }

    /// QUIC options for this network: a stream, or the connection's datagram flow.
    static func options(key: Data, datagram: Bool) -> NWProtocolQUIC.Options? {
        guard let (identity, publicKey) = identity(for: key) else { return nil }
        let o = NWProtocolQUIC.Options(alpn: [alpn])
        o.idleTimeout = 15_000
        // Packets that fit a 1280-byte MTU (Tailscale, IPv6 minimum): QUIC here
        // never shrinks them after drops, so a session across a tunnel stalls.
        o.maxUDPPayloadSize = 1232
        o.isDatagram = datagram
        o.maxDatagramFrameSize = 65535
        let sec = o.securityProtocolOptions
        sec_protocol_options_set_local_identity(sec, identity)
        sec_protocol_options_set_peer_authentication_required(sec, true)
        sec_protocol_options_set_verify_block(sec, { _, trust, done in
            let t = sec_trust_copy_ref(trust).takeRetainedValue()
            let peer = (SecTrustCopyCertificateChain(t) as? [SecCertificate])?.first
                .flatMap { SecCertificateCopyKey($0) }
                .flatMap { SecKeyCopyExternalRepresentation($0, nil) as Data? }
            done(peer == publicKey)
        }, DispatchQueue.global())
        return o
    }

    static func parameters(key: Data) -> NWParameters? {
        guard let o = options(key: key, datagram: true) else { return nil }
        let p = NWParameters(quic: o)
        p.serviceClass = .interactiveVideo
        return p
    }
}

/// Bytes before each piece of a message in a datagram:
/// strip (u8), sequence number (u32), piece (u16), pieces (u16), message type (u8), flags (u8).
let datagramHeaderSize = 11
/// Flag: the message before this one, for this strip, went over the stream (so it may be late).
private let afterStream: UInt8 = 1
/// Messages bigger than this many datagrams go over the stream: the more pieces, the likelier
/// one is lost, and a big update is not the kind whose latency anyone notices.
private let maxPieces = 16

/// The server's side: numbers each strip's video messages and sends them as datagrams or,
/// when they are big or start a strip afresh, over the stream.
final class DatagramSender {
    private let flow: NWConnection
    private let size: Int
    private var next: [UInt8: UInt32] = [:]
    private var lastByStream: Set<UInt8> = []
    private var lastWasFormat: Set<UInt8> = []
    private let lock = NSLock()
    private var pending = 0

    init(flow: NWConnection, size: Int) {
        self.flow = flow
        self.size = max(256, size)
    }

    var backlog: Int { lock.lock(); defer { lock.unlock() }; return pending }

    /// `stream` sends a whole message over the stream.
    func send(_ type: Msg, _ data: Data, stream: (Msg, Data) -> Void) {
        guard let strip = (type == .format ? data.first : data.count > 16 ? data[data.startIndex + 16] : nil) else { return }
        let seq = next[strip, default: 0]
        next[strip] = seq &+ 1
        let room = size - datagramHeaderSize
        let pieces = max(1, (data.count + room - 1) / room)
        // A format message, and the keyframe right after it, start the strip over: they must arrive.
        let keyframe = type == .video && lastWasFormat.contains(strip)
        if type == .format || keyframe || pieces > maxPieces {
            var m = Data([strip])
            withUnsafeBytes(of: seq.bigEndian) { m.append(contentsOf: $0) }
            m.append(type.rawValue)
            m.append(data)
            stream(.sequenced, m)
            lastByStream.insert(strip)
            if type == .format { lastWasFormat.insert(strip) } else { lastWasFormat.remove(strip) }
            return
        }
        let flags: UInt8 = lastByStream.contains(strip) ? afterStream : 0
        lastByStream.remove(strip)
        lastWasFormat.remove(strip)
        for i in 0..<pieces {
            var d = Data(capacity: size)
            d.append(strip)
            withUnsafeBytes(of: seq.bigEndian) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(i).bigEndian) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(pieces).bigEndian) { d.append(contentsOf: $0) }
            d.append(type.rawValue)
            d.append(flags)
            let from = data.startIndex + i * room
            d.append(data[from..<min(from + room, data.endIndex)])
            let n = d.count
            lock.lock(); pending += n; lock.unlock()
            flow.send(content: d, completion: .contentProcessed { [weak self] _ in
                guard let self else { return }
                self.lock.lock(); self.pending -= n; self.lock.unlock()
            })
        }
    }
}

/// The viewer's side: puts each strip's messages back together and in order, whichever way they
/// came. When one is lost, that strip's updates are dropped until the server, asked for it,
/// sends the strip afresh.
final class Reassembly {
    private struct Message {
        var type: Msg
        var pieces: [Data?]
        var have = 0
        var started: Double
        var completed: Double?
        var afterStream = false
    }
    private struct Strip {
        var expected: UInt32?
        var broken = false
        var messages: [UInt32: Message] = [:]
        var askedAt = -10.0
    }
    private var strips: [Int: Strip] = [:]
    private let deliver: (Msg, Data) -> Void
    private let ask: (Int) -> Void
    private(set) var lost = 0

    init(deliver: @escaping (Msg, Data) -> Void, ask: @escaping (Int) -> Void) {
        self.deliver = deliver
        self.ask = ask
    }

    func datagram(_ d: Data) {
        guard d.count > datagramHeaderSize else { return }
        let b = [UInt8](d.prefix(datagramHeaderSize))
        let strip = Int(b[0])
        let seq = UInt32(b[1]) << 24 | UInt32(b[2]) << 16 | UInt32(b[3]) << 8 | UInt32(b[4])
        let piece = Int(b[5]) << 8 | Int(b[6]), pieces = Int(b[7]) << 8 | Int(b[8])
        guard let type = Msg(rawValue: b[9]), pieces > 0, pieces <= 4096, piece < pieces else { return }
        var st = strips[strip] ?? Strip()
        if let e = st.expected, seq < e { return }   // already given up on
        let now = CACurrentMediaTime()
        var m = st.messages[seq] ?? Message(type: type, pieces: Array(repeating: nil, count: pieces), started: now)
        guard m.pieces.count == pieces, m.pieces[piece] == nil else { return }
        m.pieces[piece] = d.dropFirst(datagramHeaderSize)
        m.have += 1
        m.afterStream = b[10] & afterStream != 0
        if m.have == pieces { m.completed = now }
        st.messages[seq] = m
        strips[strip] = st
        drain(strip)
    }

    /// A whole message that came over the stream (a `.sequenced` payload).
    func whole(_ payload: Data) {
        guard payload.count >= 6, let type = Msg(rawValue: payload[payload.startIndex + 5]) else { return }
        let b = [UInt8](payload.prefix(5))
        let strip = Int(b[0])
        let seq = UInt32(b[1]) << 24 | UInt32(b[2]) << 16 | UInt32(b[3]) << 8 | UInt32(b[4])
        var st = strips[strip] ?? Strip()
        if let e = st.expected, seq < e { return }
        let now = CACurrentMediaTime()
        st.messages[seq] = Message(type: type, pieces: [payload.dropFirst(6)], have: 1, started: now, completed: now)
        strips[strip] = st
        drain(strip)
    }

    /// Call often (every 20 ms or so): finds losses when nothing newer arrives to show them.
    func tick() {
        let now = CACurrentMediaTime()
        for s in strips.keys {
            drain(s)
            if strips[s]!.broken, now - strips[s]!.askedAt > 0.5 { askFor(s, now) }
        }
    }

    private func askFor(_ s: Int, _ now: Double) {
        guard now - strips[s]!.askedAt > 0.2 else { return }
        strips[s]!.askedAt = now
        ask(s)
    }

    private func drain(_ s: Int) {
        let now = CACurrentMediaTime()
        while var st = strips[s] {
            guard let e = st.expected else {
                // Nothing yet: start at the first format message, which begins the strip.
                guard let first = st.messages.filter({ $0.value.completed != nil && $0.value.type == .format }).keys.min() else { return }
                st.messages = st.messages.filter { $0.key >= first }
                st.expected = first
                strips[s] = st
                continue
            }
            if let m = st.messages[e], m.completed != nil {
                st.messages[e] = nil
                st.expected = e &+ 1
                if m.type == .format { st.broken = false }
                strips[s] = st
                let data = m.pieces.count == 1 ? m.pieces[0]! : m.pieces.reduce(into: Data()) { $0.append($1!) }
                if !st.broken {
                    deliver(m.type, data)
                } else if m.type == .video {
                    deliver(.video, data.prefix(videoHeaderSize))   // undecodable, but it may say to show the frame
                }
                continue
            }
            // The one wanted next is missing or incomplete. Lost, or only late?
            var lostIt = st.messages[e].map { now - $0.started > 0.05 } ?? false
            if let (seq, m) = st.messages.filter({ $0.key > e && $0.value.completed != nil }).min(by: { $0.key < $1.key }) {
                let patience = seq == e &+ 1 && m.afterStream ? 1.5 : 0.03   // over the stream it may just be slow
                if now - m.completed! > patience { lostIt = true }
            }
            guard lostIt else { return }
            lost += 1
            st.messages[e] = nil
            st.expected = e &+ 1
            st.broken = true
            strips[s] = st
            askFor(s, now)
        }
    }
}
