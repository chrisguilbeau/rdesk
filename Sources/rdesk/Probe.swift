import AppKit
import Network
import VideoToolbox

/// A headless client for measuring: it asks for a 2560x1440 Retina desktop, decodes what
/// arrives and reports. Server-side timings also go to the server's log.
///   --tone    send a 440 Hz tone as the microphone
///   --reports   print each link report
///   --noreport  send no link reports, as a viewer before 0.5 (the server keeps fixed settings)
///   --420     ask for 4:2:0 colour even where this Mac decodes 4:4:4
///   --click   click the middle of the screen repeatedly and time how long the change it
///             causes takes to come back as a decoded frame (needs something there that
///             changes brightness when clicked)
final class Probe {
    private let conn: Conn
    private let seconds: Double
    private let flags: Set<String>
    private var formats: [Int: CMVideoFormatDescription] = [:]
    private var decoders: [Int: VTDecompressionSession] = [:]
    private var rows: [Int: (y: Int, h: Int)] = [:]
    private var fullHeight = 0, strips = 0, badDecodes = 0, wrongLuma = 0
    private var pendingStage: [Double]?
    private var frames = 0, bytes = 0, audioBytes = 0
    private var first = 0.0
    private var offset = 0.0, bestRTT = Double.infinity   // server clock - client clock
    private var phase = 0.0
    // Click test
    private var clickAt: Double?
    private var luma = -1
    private var trials: [[Double]] = []   // total, click->captured, capture->encoded, encoded->received, decode
    private var missed = 0
    private var stages: [[Double]] = []   // every frame: capture->encoded, encoded->received, decode

    init(host: String, key: Data, seconds: Double, flags: Set<String>) {
        let parts = host.split(separator: ":")
        let port = NWEndpoint.Port(rawValue: parts.count == 2 ? UInt16(parts[1]) ?? 5999 : 5999)!
        conn = Conn(to: .hostPort(host: NWEndpoint.Host(String(parts[0])), port: port), key: key, quic: !flags.contains("--tcp"))
        self.seconds = seconds
        self.flags = flags
    }

    func start() {
        conn.onReady = { [self] in
            let size = ScreenSize(width: 2560, height: 1440, hiDPI: true, maxWidth: fullResolution,
                                  sound: !flags.contains("--nosound"), full444: !flags.contains("--420") && VideoChecks.decodes444)
            conn.send(.size, try! JSONEncoder().encode(size))
            every(0.25) { [self] in
                var d = Data()
                d.append(float64: CACurrentMediaTime())
                if !flags.contains("--noreport") {   // as the viewer does
                    let r = meter.report()
                    if flags.contains("--reports") { print(String(format: "report: %.1f MB so far, %.1f ms held up", Double(r.bytes) / 1e6, r.queueMs)) }
                    d.append(r.data)
                }
                conn.send(.ping, d)
            }
            if flags.contains("--tone") { every(0.02) { [self] in sendTone() } }
            if flags.contains("--click") { every(0.45) { [self] in click() } }
        }
        conn.onMessage = { [self] type, data in receive(type, data) }
        conn.onClose = { print("closed: \($0)"); exit(1) }
        conn.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [self] in report() }
    }

    private var timers: [DispatchSourceTimer] = []
    private func every(_ interval: Double, _ body: @escaping () -> Void) {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + interval, repeating: interval)
        t.setEventHandler(handler: body)
        t.resume()
        timers.append(t)
    }

    private func sendTone() {
        var d = Data(capacity: 1920)
        for _ in 0..<960 {
            withUnsafeBytes(of: Int16(sin(phase) * 12000)) { d.append(contentsOf: $0) }
            phase += 2 * .pi * 440 / 48000
        }
        conn.send(.mic, d)
    }

    private func click() {
        let now = CACurrentMediaTime()
        if let t = clickAt {
            guard now - t > 2 else { return }
            missed += 1   // nothing changed: give up on that one
        }
        guard luma >= 0, frames > 0, CACurrentMediaTime() - first > 6 else { return }   // let the test window appear
        clickAt = now
        for t in ["down", "up"] {
            conn.send(.input, try! JSONEncoder().encode(InputEvent(t: t, x: 0.5, y: 0.5, clicks: 1)))
        }
    }

    private let meter = LinkMeter()

    private func receive(_ type: Msg, _ data: Data) {
        let received = CACurrentMediaTime()
        meter.received(data.count + 5, encodedAt: type == .video && data.count >= 16 ? data.float64(at: 8) : nil)
        switch type {
        case .pong:
            let t0 = data.float64(at: 0), rtt = received - t0
            if rtt < bestRTT {
                bestRTT = rtt
                offset = data.float64(at: 8) - (t0 + rtt / 2)
            }
        case .audio: audioBytes += data.count
        case .format:
            let b = [UInt8](data.prefix(formatHeaderSize))
            guard b.count == formatHeaderSize, let fd = hevcFormat(from: data.dropFirst(formatHeaderSize)) else { return }
            let strip = Int(b[0])
            fullHeight = Int(b[4]) << 8 | Int(b[5])
            rows[strip] = (Int(b[6]) << 8 | Int(b[7]), Int(b[8]) << 8 | Int(b[9]))
            formats[strip] = fd
            var session: VTDecompressionSession?
            VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: nil,
                                         imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
            decoders[strip] = session
        case .video:
            guard data.count >= videoHeaderSize else { return }
            let strip = Int(data[data.startIndex + 16]), last = data[data.startIndex + 17] & 1 != 0
            bytes += data.count
            var newLuma = -1
            if data.count > videoHeaderSize {
                strips += 1
                guard let format = formats[strip], let decoder = decoders[strip], let row = rows[strip],
                      let sb = hevcSample(data.dropFirst(videoHeaderSize), format: format) else { badDecodes += 1; return }
                // Sample the middle of the screen if this strip holds it, else the strip's own middle.
                let mid = fullHeight / 2
                let holdsMiddle = mid >= row.y && mid < row.y + row.h
                var ok = false
                VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { _, _, image, _, _ in
                    guard let image else { return }
                    ok = true
                    CVPixelBufferLockBaseAddress(image, .readOnly)
                    if let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) {
                        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
                        let x = CVPixelBufferGetWidthOfPlane(image, 0) / 2
                        let y = holdsMiddle ? min(mid - row.y + 10, row.h - 1) : row.h / 2
                        let v = Int(base.load(fromByteOffset: y * stride + x, as: UInt8.self))
                        if holdsMiddle { newLuma = v }
                        // --verify: the server's test pattern gives strip i a brightness of 40 + 20 i at its middle.
                        if self.flags.contains("--verify"), !holdsMiddle, abs(v - (40 + 20 * strip)) > 6 { self.wrongLuma += 1 }
                    }
                    CVPixelBufferUnlockBaseAddress(image, .readOnly)
                }
                if !ok { badDecodes += 1 }
            }
            let decoded = CACurrentMediaTime()
            let captured = data.float64(at: 0) - offset, encoded = data.float64(at: 8) - offset   // in this Mac's clock
            if let t = clickAt, newLuma >= 0, luma >= 0, abs(newLuma - luma) > 80 {
                trials.append([decoded - t, captured - t, encoded - captured, received - encoded, decoded - received])
                clickAt = nil
            }
            if newLuma >= 0 { luma = newLuma }
            guard last else { return }
            if frames == 0 { first = received }
            frames += 1
            stages.append([encoded - captured, received - encoded, decoded - received])
        default: break
        }
    }

    private func report() {
        let dt = max(CACurrentMediaTime() - first, 0.001)
        print(String(format: "%d frames, %.0f fps, %.1f strips per frame, %.1f Mbps, %.1f s of audio, ping %.1f ms, %d failed decodes",
                     frames, Double(frames) / dt, Double(strips) / Double(max(frames, 1)), Double(bytes) * 8 / dt / 1e6,
                     Double(audioBytes) / 192000, bestRTT * 1000, badDecodes))
        print("over \(conn.transport), \(conn.videoLost) video updates lost")
        if flags.contains("--verify") { print("test pattern: \(wrongLuma) strips with the wrong brightness") }
        func line(_ name: String, _ rows: [[Double]], _ labels: [String]) {
            guard !rows.isEmpty else { return }
            let parts = labels.enumerated().map { i, label -> String in
                let v = rows.map { $0[i] * 1000 }.sorted()
                return String(format: "%@ %.0f (p90 %.0f)", label, v[v.count / 2], v[min(v.count - 1, v.count * 9 / 10)])
            }
            print("\(name), median ms: " + parts.joined(separator: ", "))
        }
        line("all \(stages.count) frames (timed at the last strip)", stages, ["capture>encoded", "encoded>received", "decode"])
        line("\(trials.count) clicks (\(missed) missed)", trials,
             ["click>decoded frame", "click>captured", "capture>encoded", "encoded>received", "decode"])
        exit(0)
    }
}
