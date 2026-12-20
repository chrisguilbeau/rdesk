import AppKit
import CoreMedia
import CommonCrypto
import CryptoKit
import Network

// Wire format: one QUIC stream (see Quic.swift), or one TCP connection with TLS, both keyed by
// the network key. Every message is [type: u8][length: u32 big-endian][payload].
// Over QUIC, small video updates go in datagrams instead.
enum Msg: UInt8 {
    case format = 1   // server -> client: one strip's place on screen and its HEVC parameter sets
    case video = 2    // server -> client: capture and encoded times (Float64, server clock), strip, flags, HEVC data
    case audio = 3    // server -> client: 48 kHz stereo Int16 interleaved PCM
    case clip = 4     // both ways: clipboard text, UTF-8
    case input = 5    // client -> server: JSON InputEvent
    case keyReq = 6   // client -> server: please send a keyframe; payload empty (all strips) or one strip's index
    case mic = 7      // client -> server: microphone, 48 kHz mono Int16 PCM
    case cursor = 9   // server -> client: cursor shape: hot spot x, y and size w, h (Float32, points), then PNG
    case ping = 10    // client -> server: client time (Float64), then optionally a LinkReport
    case pong = 11    // server -> client: that client time, then the server's time (Float64)
    case size = 8     // client -> server, first message: JSON ScreenSize the desktop should take
    case sequenced = 12   // server -> client, QUIC only: a numbered .format or .video message, as in Quic.swift
}

struct InputEvent: Codable {
    var t: String            // move, drag, down, up, scroll, key
    var x = 0.0, y = 0.0     // 0...1 across the remote display, origin top-left
    var b = 0                // button: 0 left, 1 right, 2 other
    var clicks = 0
    var dx = 0.0, dy = 0.0   // scroll, in pixels
    var code = 0             // virtual key code
    var down = false
    var flags: UInt64 = 0    // modifier flags
}

/// Bonjour service the server advertises and the viewer looks for.
let bonjourType = "_rdesk._tcp"

/// The client's screen. width 0 means "share your display as it is".
/// What a viewer measured of the link since its last report, sent after a ping's time.
/// Older servers read only the time.
struct LinkReport {
    static let size = 12
    var bytes: UInt64        // received in all, so far
    var queueMs: Float32     // the least any video was held up in the network lately, in ms: a standing queue
    var data: Data {
        var d = Data()
        withUnsafeBytes(of: bytes.bigEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: queueMs.bitPattern.bigEndian) { d.append(contentsOf: $0) }
        return d
    }
    init(bytes: UInt64, queueMs: Float32) { self.bytes = bytes; self.queueMs = queueMs }
    init?(_ d: Data) {
        guard d.count >= Self.size else { return nil }
        let b = [UInt8](d.prefix(Self.size))
        bytes = b[0..<8].reduce(0) { $0 << 8 | UInt64($1) }
        queueMs = Float32(bitPattern: b[8..<12].reduce(0) { $0 << 8 | UInt32($1) })
        guard queueMs.isFinite else { return nil }
    }
}

/// Measures, on the viewer, how late video arrives compared with the quickest it has come:
/// the excess is time spent queued in the network. A frame's strips go out together, so the
/// last of them always waits a little; what counts is the least wait in an interval, which
/// only grows when a queue stands in the network. The two Macs' clocks need not agree, only
/// tick at the same rate. Not thread-safe: call from one queue.
final class LinkMeter {
    private(set) var bytes: UInt64 = 0
    private var best = [Double](repeating: .infinity, count: 2)   // quickest, this and the last 5 s
    private var bucketStart = 0.0
    private var least = Double.infinity

    func received(_ n: Int, encodedAt sent: Double?) {
        bytes += UInt64(n)
        guard let sent, sent.isFinite else { return }
        let now = CACurrentMediaTime()
        if now - bucketStart > 5 { best = [.infinity, best[0]]; bucketStart = now }
        let transit = now - sent
        best[0] = min(best[0], transit)
        least = min(least, transit - min(best[0], best[1]))
    }

    /// The report for now; starts a new interval.
    func report() -> LinkReport {
        defer { least = .infinity }
        return LinkReport(bytes: bytes, queueMs: least.isFinite ? Float32(least * 1000) : 0)
    }
}

struct ScreenSize: Codable, Equatable {
    var width = 0, height = 0   // points
    var hiDPI = false           // 2 pixels per point
    var maxWidth = 0            // widest video wanted, in pixels; 0 = the server's default
    var sound = true            // send the server's sound to the client; false = it keeps playing there
    var full444: Bool? = nil    // the client decodes 4:4:4 colour in hardware (0.6 on)
}

/// The network key: every Mac given the same words is in the same rdesk network and can
/// connect to any other one in it that shares its screen.
/// Widest video a viewer asks for: no limit in practice. (Servers before 0.4 sent at most 3840
/// wide to a viewer that asked for nothing, so viewers still ask.)
let fullResolution = 8192

enum NetworkKey {
    /// PBKDF2 rounds: slow on purpose (about 0.3 s on Apple silicon, longer on Intel), so every
    /// guess at the words costs as much. It is done once, when the words are typed. Part of
    /// the protocol: changing it, or the salt, makes a different network.
    static let rounds: UInt32 = 2_000_000
    private static let salt = Array("rdesk network key 1".utf8)
    private static let account = "network key"

    /// The 32-byte key for these words. Slow; keep it off the main thread.
    static func derive(_ words: String) -> Data {
        let w = words.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = [UInt8](repeating: 0, count: 32)
        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), w, w.utf8.count, salt, salt.count,
                             CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds, &out, out.count)
        return Data(out)
    }

    /// Where the key is kept: a file only this user can read. Not the keychain, which asks again
    /// after every rebuild of a self-signed app before letting it read its own item.
    private static var file: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/rdesk/network-key")
    }

    /// The key this Mac uses (only the derived key, not the words).
    /// RDESK_KEY in the environment (the words) overrides it, for the command-line tools.
    static var current: Data? {
        if let w = ProcessInfo.processInfo.environment["RDESK_KEY"], !w.isEmpty { return derive(w) }
        if let hex = try? String(contentsOf: file, encoding: .utf8), let key = Data(hex: hex.trimmingCharacters(in: .whitespacesAndNewlines)), key.count == 32 {
            return key
        }
        // Kept in the keychain by the first version with network keys: move it to the file, once.
        if let hex = Keychain.load(account), let key = Data(hex: hex), key.count == 32 {
            save(key)
            Keychain.delete(account)
            return key
        }
        return nil
    }

    static func save(_ key: Data) {
        let dir = file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: file.path, contents: Data(key.hex.utf8), attributes: [.posixPermissions: 0o600])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// A short public name for a network, for telling networks apart in the list of Macs.
    /// It reveals nothing beyond what a recorded connection attempt already would.
    static func fingerprint(_ key: Data) -> String {
        Data(SHA256.hash(data: Data("rdesk fingerprint".utf8) + key)).prefix(4).hex
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    init?(hex: String) {
        var d = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            guard let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex), let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            d.append(b)
            i = j
        }
        self = d
    }
}

/// TLS with the network key as a pre-shared key: encrypts the session and rejects anyone
/// who is not in the network.
func netParams(key: Data) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    let keyData = key.withUnsafeBytes { DispatchData(bytes: $0) }
    let identity = Data("rdesk network".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
    let sec = tls.securityProtocolOptions
    sec_protocol_options_add_pre_shared_key(sec, keyData as __DispatchData, identity as __DispatchData)
    sec_protocol_options_append_tls_ciphersuite(
        sec, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 10
    let params = NWParameters(tls: tls, tcp: tcp)
    params.serviceClass = .interactiveVideo
    return params
}

/// A framed message connection, over QUIC or TCP.
final class Conn {
    private(set) var c: NWConnection
    var onReady: (() -> Void)?
    var onMessage: ((Msg, Data) -> Void)?
    var onClose: ((String) -> Void)?
    private let lock = NSLock()
    private var pending = 0
    private var closed = false
    /// QUIC only: the connection the stream belongs to, and video by datagram each way.
    private var group: NWConnectionGroup?
    private var sender: DatagramSender?
    private var reassembly: Reassembly?
    private var ticker: DispatchSourceTimer?
    /// Where to dial, for a connection this side opens.
    private var dial: (endpoint: NWEndpoint, key: Data, interface: NWInterface?, quic: Bool)?
    /// "QUIC" or "TCP".
    private(set) var transport = "TCP"

    /// A connection the listener accepted over TCP.
    init(_ c: NWConnection) { self.c = c }

    /// One the QUIC listener accepted: a stream of `group`.
    init(stream: NWConnection, group: NWConnectionGroup) {
        c = stream
        self.group = group
        transport = "QUIC"
    }

    /// One to open: QUIC if it comes up quickly, else TCP (an older rdesk, or UDP blocked).
    init(to endpoint: NWEndpoint, key: Data, interface: NWInterface? = nil, quic: Bool = true) {
        let params = netParams(key: key)
        params.requiredInterface = interface
        c = NWConnection(to: endpoint, using: params)
        dial = (endpoint, key, interface, quic)
    }

    /// Bytes handed to the network but not yet sent.
    var backlog: Int {
        lock.lock(); defer { lock.unlock() }
        return pending + (sender?.backlog ?? 0)
    }

    func start(queue: DispatchQueue) {
        if let dial, dial.quic, let params = Quic.parameters(key: dial.key) {
            params.requiredInterface = dial.interface
            startQuic(params, queue: queue)
        } else {
            startStream(queue: queue)
        }
    }

    private func startStream(queue: DispatchQueue) {
        c.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.onReady?()
                self?.read()
            case .waiting(let e):
                if case .tls = e { self?.close("not in this network (different network key)") } else { print("waiting: \(e)") }
            case .failed(let e): self?.close("\(e)")
            case .cancelled: self?.close("closed")
            case .preparing, .setup: break
            default: break
            }
        }
        c.start(queue: queue)
    }

    /// Server side, once the QUIC connection is up: video goes out through its datagram flow.
    func attachDatagrams(_ flow: NWConnection, size: Int) {
        sender = DatagramSender(flow: flow, size: size)
    }

    /// Sends a video message (.format or .video): by datagram over QUIC, else like any other.
    func sendVideo(_ type: Msg, _ payload: Data) {
        if let sender { sender.send(type, payload) { send($0, $1) } } else { send(type, payload) }
    }

    private func startQuic(_ params: NWParameters, queue: DispatchQueue) {
        guard let dial, let options = Quic.options(key: dial.key, datagram: false),
              let flowOptions = Quic.options(key: dial.key, datagram: true) else { return startStream(queue: queue) }
        let g = NWConnectionGroup(with: NWMultiplexGroup(to: dial.endpoint), using: params)
        group = g
        var settled = false
        let fallBack = { [weak self] (why: String) in
            guard let self, !settled, !self.closed else { return }
            settled = true
            print("QUIC: \(why); using TCP")
            g.cancel()
            self.group = nil
            self.startStream(queue: queue)
        }
        let r = Reassembly(deliver: { [weak self] type, data in self?.onMessage?(type, data) },
                           ask: { [weak self] strip in self?.send(.keyReq, Data([UInt8(strip)])) })
        reassembly = r
        g.setReceiveHandler { _, d, _ in if let d { r.datagram(d) } }
        g.newConnectionHandler = { $0.cancel() }   // the server opens nothing
        g.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard !settled else { return }
                settled = true
                transport = "QUIC"
                // The datagram flow, then the stream for everything else.
                NWConnection(from: g, using: flowOptions)?.start(queue: queue)
                guard let stream = NWConnection(from: g, using: options) else { return close("no QUIC stream") }
                c = stream
                let t = DispatchSource.makeTimerSource(queue: queue)
                t.schedule(deadline: .now() + 0.02, repeating: 0.02)
                t.setEventHandler { r.tick() }
                t.resume()
                ticker = t
                startStream(queue: queue)
            case .waiting(let e):
                if case .tls = e, !settled { settled = true; g.cancel(); close("not in this network (different network key)") }
            case .failed(let e):
                if !settled { fallBack("\(e)") } else if transport == "QUIC" { close("\(e)") }
            case .cancelled:
                if transport == "QUIC" { close("closed") }
            default: break
            }
        }
        g.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 2) { fallBack("no answer") }
    }

    /// Video updates lost in transit, over QUIC.
    var videoLost: Int { reassembly?.lost ?? 0 }

    func send(_ type: Msg, _ payload: Data) {
        var d = Data(capacity: payload.count + 5)
        d.append(type.rawValue)
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { d.append(contentsOf: $0) }
        d.append(payload)
        let n = d.count
        lock.lock(); pending += n; lock.unlock()
        c.send(content: d, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.lock.lock(); self.pending -= n; self.lock.unlock()
        })
    }

    private func read() {
        c.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] d, _, _, err in
            guard let self else { return }
            guard let h = d.map({ [UInt8]($0) }), h.count == 5 else {
                return self.close(err.map { "\($0)" } ?? "closed by peer")
            }
            let len = Int(h[1]) << 24 | Int(h[2]) << 16 | Int(h[3]) << 8 | Int(h[4])
            guard let type = Msg(rawValue: h[0]), len <= 64 << 20 else { return self.close("bad message") }
            if len == 0 {
                self.onMessage?(type, Data())
                return self.read()
            }
            if type == .sequenced, let r = self.reassembly {
                return self.c.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] d, _, _, err in
                    guard let self else { return }
                    guard let d, d.count == len else { return self.close(err.map { "\($0)" } ?? "closed by peer") }
                    r.whole(d)
                    self.read()
                }
            }
            self.c.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] d, _, _, err in
                guard let self else { return }
                guard let d, d.count == len else {
                    return self.close(err.map { "\($0)" } ?? "closed by peer")
                }
                self.onMessage?(type, d)
                self.read()
            }
        }
    }

    func close(_ reason: String = "closed") {
        lock.lock()
        let was = closed
        closed = true
        lock.unlock()
        if was { return }
        c.cancel()
        group?.cancel()
        ticker?.cancel()
        let h = onClose
        onReady = nil; onMessage = nil; onClose = nil
        h?(reason)
    }
}

/// Watches the local clipboard for text changes and applies remote ones.
final class ClipboardSync {
    private let pb = NSPasteboard.general
    private var last: Int
    private var text: String?   // what both sides last agreed on; the same text is not sent back,
                                // or two Macs viewing each other would pass it around for ever
    private let timer = DispatchSource.makeTimerSource(queue: .main)

    init(onLocalChange: @escaping (String) -> Void) {
        last = pb.changeCount
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [unowned self] in
            guard pb.changeCount != last else { return }
            last = pb.changeCount
            if let s = pb.string(forType: .string), !s.isEmpty, s != text {
                text = s
                onLocalChange(s)
            }
        }
        timer.resume()
    }

    func apply(_ text: String) {
        DispatchQueue.main.async { [self] in
            self.text = text
            pb.clearContents()
            pb.setString(text, forType: .string)
            last = pb.changeCount
        }
    }
}

func localIPs() -> [String] {
    var out: [String] = []
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [] }
    defer { freeifaddrs(list) }
    var p = list
    while let a = p {
        p = a.pointee.ifa_next
        guard let sa = a.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
              a.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            let ip = String(cString: host)
            if !ip.hasPrefix("169.254.") { out.append(ip) }
        }
    }
    return out
}

/// Secrets rdesk keeps in the login keychain.
enum Keychain {
    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "rdesk", kSecAttrAccount: account]
    }

    static func save(_ password: String, for account: String) {
        SecItemDelete(query(account) as CFDictionary)
        var q = query(account)
        q[kSecValueData] = Data(password.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }

    static func delete(_ account: String) { SecItemDelete(query(account) as CFDictionary) }

    static func load(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(decoding: d, as: UTF8.self)
    }
}

/// Bytes before the HEVC data in a video message: two Float64 timestamps, the strip index
/// (u8) and flags (u8; 1 = last strip of this frame, show it now). The data may be empty.
let videoHeaderSize = 18
/// Bytes before the parameter sets in a format message.
let formatHeaderSize = 10

extension Data {
    func float64(at offset: Int) -> Double {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Float64.self) }
    }

    mutating func append(float64 v: Double) {
        Swift.withUnsafeBytes(of: v) { append(contentsOf: $0) }
    }
}

/// Builds a video format from parameter sets (u8 count, then u16 length + bytes per set).
func hevcFormat(from data: Data) -> CMVideoFormatDescription? {
    let b = [UInt8](data)
    guard let count = b.first.map(Int.init), count > 0 else { return nil }
    var sets: [UnsafeMutableBufferPointer<UInt8>] = []
    defer { sets.forEach { $0.deallocate() } }
    var i = 1
    for _ in 0..<count {
        guard i + 2 <= b.count else { return nil }
        let n = Int(b[i]) << 8 | Int(b[i + 1])
        i += 2
        guard n > 0, i + n <= b.count else { return nil }
        let p = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: n)
        _ = p.initialize(from: b[i..<i + n])
        sets.append(p)
        i += n
    }
    var fd: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
        allocator: nil, parameterSetCount: count,
        parameterSetPointers: sets.map { UnsafePointer($0.baseAddress!) }, parameterSetSizes: sets.map(\.count),
        nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
    return fd
}

/// Wraps one frame's HEVC bytes (a video message without its header) for decoding.
func hevcSample(_ data: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
    let n = data.count
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil, customBlockSource: nil,
        offsetToData: 0, dataLength: n, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
    guard let block else { return nil }
    data.withUnsafeBytes {
        _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n)
    }
    var sb: CMSampleBuffer?
    var size = n
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
    CMSampleBufferCreateReady(
        allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
        sampleBufferOut: &sb)
    return sb
}

/// Why these words would make a poor network key, or nil if they will do.
func keyProblem(_ words: String) -> String? {
    words.trimmingCharacters(in: .whitespacesAndNewlines).count < 12
        ? "Use at least 12 characters: a few words you will remember is best." : nil
}
