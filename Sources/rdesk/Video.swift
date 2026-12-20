import CoreMedia
import Foundation
import QuartzCore
import VideoToolbox

/// Encodes the screen as horizontal strips, each with its own hardware encoder, and only the
/// strips whose pixels changed. Measured on an M1 at 5120x2880: a change inside one strip
/// takes about 8 ms to encode instead of about 36 ms for the whole frame, and a full-screen
/// change costs about the same as before.
///
/// Up to `framesInFlight` frames encode at once: a frame's encode time is mostly waiting on
/// the hardware, which can take the next one meanwhile. Each frame is sent whole and in
/// order once all its strips are done. While the pipeline is full, only the newest captured
/// frame waits.
///
/// Where the encoder allows it (Apple silicon), each strip has two encoders: a sharp one that
/// works to a quality and a fast one that works to a bitrate. A strip uses the sharp one for
/// typing and other occasional changes, which cost no more there, and the fast one while it is
/// moving; once it has been still for a moment it is sent again, sharp. Switching encoders
/// costs one keyframe. Everything here runs on `queue`.
final class StripEncoder {
    static let stripCount = 8
    static let framesInFlight = Int(ProcessInfo.processInfo.environment["RDESK_FRAMES_IN_FLIGHT"] ?? "") ?? 2
    let queue = DispatchQueue(label: "rdesk.video")
    /// Delivers `.format` and `.video` messages, in order.
    var send: ((Msg, Data) -> Void)?
    /// True while the network is behind; frames wait instead of piling up.
    var backlogged: (() -> Bool)?
    /// True when nothing is waiting to go out: the moment to sharpen.
    var networkIdle: (() -> Bool)?

    /// A strip that changes this many times within `motionWindow` is moving: fast encoder.
    static let motionChanges = 4, motionWindow = 0.1
    /// Still this long after moving: sent again, sharp.
    static let stillBeforeSharpen = 0.3

    private final class Strip {
        let index: Int, y: Int, h: Int
        let session: VTCompressionSession       // fast: to a bitrate
        var sharp: VTCompressionSession?        // to a quality, where the encoder can
        let pool: CVPixelBufferPool
        var ref: CVPixelBuffer?   // the pixels last handed to the encoder
        var isSharp = false       // which encoder the client's decoder is following
        var changes: [Double] = []
        var lastChange = 0.0
        init(index: Int, y: Int, h: Int, session: VTCompressionSession, sharp: VTCompressionSession?, pool: CVPixelBufferPool) {
            self.index = index; self.y = y; self.h = h; self.session = session; self.sharp = sharp; self.pool = pool
        }
    }

    /// A frame being encoded; its messages wait here until it and every frame before it are done.
    private final class Frame {
        let started: Double
        var remaining: Int
        var messages: [(Msg, Data)] = []
        init(started: Double, remaining: Int) { self.started = started; self.remaining = remaining }
    }

    private var strips: [Strip] = []
    private var width = 0, height = 0
    private var generation = 0
    private var frames: [Frame] = []            // in flight, oldest first
    private var pending: (CVPixelBuffer, CMTime)?
    private var latest: (CVPixelBuffer, CMTime)?
    private var forceKey = true
    private var keyStrips = Set<Int>()          // strips to send afresh next time, asked for one by one
    private var retrying = false
    private var wifi = true
    private var format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    private var planes: [(bytes: Int, shift: Int)] = []
    private var bitrate = 0
    private var quality: Double?
    private lazy var sharpenTimer: DispatchSourceTimer = {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.05, repeating: 0.05)
        t.setEventHandler { [weak self] in self?.sharpen() }
        t.resume()
        return t
    }()
    private var complained = false              // an encoder error is logged once per setup
    // Logged every few seconds.
    private var statFrames = 0, statStrips = 0, statSkipped = 0, statBytes = 0, statSharpened = 0, statToFast = 0
    private var statPrep = 0.0, statEncode = 0.0, statWait = 0.0, statSince = CACurrentMediaTime()

    /// Call with `queue.sync`. Returns false if the encoders could not be created.
    /// `format` is the captured frames' pixel format, 4:2:0 or 4:4:4 (8-bit, video range).
    /// `quality` is the sharp encoders' (0-1), or nil for none.
    func configure(width: Int, height: Int, format: OSType, bitrate: Int, quality: Double?, wifi: Bool) -> Bool {
        reset()
        self.width = width
        self.height = height
        self.format = format
        self.bitrate = bitrate
        self.quality = quality
        self.wifi = wifi
        // Bytes of each row compared and copied, and rows per pixel row (as a shift), per plane.
        planes = format == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange ? [(width, 0), (width * 2, 0)] : [(width, 0), (width, 1)]
        _ = sharpenTimer
        let n = Self.stripCount
        let stripHeight = max(64, ((height + n - 1) / n + 1) & ~1)
        var y = 0
        while y < height {
            var h = min(stripHeight, height - y)
            if height - y - h < 64 { h = height - y }   // no sliver at the bottom
            // Each strip keeps to its own budget, so the total stays near `bitrate` (a little
            // over when the whole screen is moving).
            let s = Self.makeSession(width: width, height: h, format: format, bitrate: bitrate * 5 / 4 / n, quality: nil)
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: h,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ] as CFDictionary, &pool)
            guard let s, let pool else {
                print("could not create the video encoder for \(width)x\(h)")
                reset()
                return false
            }
            strips.append(Strip(index: strips.count, y: y, h: h, session: s, sharp: sharpSession(height: h), pool: pool))
            y += h
        }
        if quality != nil, strips.first?.sharp == nil { print("video encoder: no sharp mode here") }
        return true
    }

    /// An encoder for one strip: fast, to a bitrate, or sharp, to a quality.
    static func makeSession(width: Int, height: Int, format: OSType, bitrate: Int, quality: Double?) -> VTCompressionSession? {
        // Fast 4:2:0 takes any encoder; the rest are too slow in software.
        let hardware = quality != nil || format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var s: VTCompressionSession?
        let made = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: hardware ? [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary : nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard let s else {
            if quality == nil { print("video encoder: could not create one (\(made)) for \(width)x\(height)") }
            return nil
        }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        #if arch(x86_64)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        #endif
        // 4:4:4 picks its own profile (Main 4:4:4, "RExt").
        if format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        }
        // Keyframes are only needed on connect, on request, and on switching encoders.
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 36000 as CFNumber)
        var ok = true
        if let quality {
            // An encoder can't change its quality later: it accepts the new value and ignores it.
            ok = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality, value: quality as CFNumber) == noErr
        } else {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFNumber)
        }
        let ready = VTCompressionSessionPrepareToEncodeFrames(s)
        guard ok, ready == noErr || quality == nil else {
            VTCompressionSessionInvalidate(s)
            return nil
        }
        if ready != noErr { print("video encoder: not ready (\(ready)) for \(width)x\(height)") }
        return s
    }

    /// A new budget for the fast encoders, which they follow from their next frame.
    func setBitrate(_ bitrate: Int) {
        queue.async { [self] in
            self.bitrate = bitrate
            for s in strips {
                VTSessionSetProperty(s.session, key: kVTCompressionPropertyKey_AverageBitRate, value: (bitrate * 5 / 4 / strips.count) as CFNumber)
            }
        }
    }

    /// A new quality for the sharp encoders. An encoder can't change its quality, so each
    /// strip gets a new one; strips that were sharp go back through the fast encoder, and
    /// are sharpened again once still.
    func setQuality(_ quality: Double) {
        queue.async { [self] in
            self.quality = quality
            for s in strips {
                guard let old = s.sharp else { continue }
                VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)   // nothing left hanging
                VTCompressionSessionInvalidate(old)
                s.sharp = sharpSession(height: s.h)
                if s.isSharp {
                    s.isSharp = false
                    keyStrips.insert(s.index)
                }
            }
        }
    }

    /// A strip's encoder that works to a quality, where this Mac's check found that fast enough.
    private func sharpSession(height: Int) -> VTCompressionSession? {
        guard let quality, VideoChecks.encoder.sharp else { return nil }
        return Self.makeSession(width: width, height: height, format: format, bitrate: 0, quality: quality)
    }

    /// Call with `queue.sync`.
    func reset() {
        generation += 1
        strips.forEach {
            VTCompressionSessionInvalidate($0.session)
            if let sharp = $0.sharp { VTCompressionSessionInvalidate(sharp) }
        }
        strips = []
        frames = []
        pending = nil
        latest = nil
        forceKey = true
        complained = false
    }

    private func complain(_ what: String, _ status: OSStatus) {
        guard !complained else { return }
        complained = true
        print("video encoder: \(what) failed (\(status)) at \(width)x\(strips.first?.h ?? 0) per strip")
    }

    /// A newly captured frame.
    func submit(_ pixels: CVPixelBuffer, at time: CMTime) {
        let got = CVPixelBufferGetPixelFormatType(pixels)
        if got != format, !strips.isEmpty {
            // Capture didn't give the colour format asked for: encode what it does give.
            let known = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange]
            guard known.contains(got) else {
                print("capture: unexpected pixel format \(got)")
                return reset()
            }
            print("capture gave \(got == known[0] ? "4:2:0" : "4:4:4") colour; encoding that")
            guard configure(width: width, height: height, format: got, bitrate: bitrate, quality: quality, wifi: wifi) else { return }
        }
        if pending != nil { statSkipped += 1 }
        latest = (pixels, time)
        pending = (pixels, time)
        pump()
    }

    /// Sends the whole screen again (or one strip of it), even if nothing on it changes.
    func requestKeyframe(strip: Int? = nil) {
        queue.async { [self] in
            if let strip { keyStrips.insert(strip) } else { forceKey = true }
            if pending == nil { pending = latest }
            pump()
        }
    }

    private func pump() {
        guard frames.count < Self.framesInFlight, let (pixels, time) = pending else { return }
        if backlogged?() == true {
            // Try again shortly rather than dropping: this may be the last frame for a while.
            guard !retrying else { return }
            retrying = true
            queue.asyncAfter(deadline: .now() + 0.005) { [self] in
                retrying = false
                pump()
            }
            return
        }
        pending = nil
        encode(pixels, captured: time)
    }

    private func encode(_ frame: CVPixelBuffer, captured: CMTime) {
        let t0 = CACurrentMediaTime()
        let forced = forceKey ? Set(strips.indices) : keyStrips
        forceKey = false
        keyStrips = []
        // Find the strips that changed and copy them out, all strips at once across the cores.
        var changed = [CVPixelBuffer?](repeating: nil, count: strips.count)
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        changed.withUnsafeMutableBufferPointer { changed in
            let changed = changed, strips = strips
            DispatchQueue.concurrentPerform(iterations: strips.count) { i in
                let s = strips[i]
                if !forced.contains(i), let ref = s.ref, self.same(frame, ref, s) { return }
                changed[i] = self.copyStrip(frame, s)
            }
        }
        CVPixelBufferUnlockBaseAddress(frame, .readOnly)
        var jobs: [(Strip, CVPixelBuffer)] = []
        var keys = forced
        for (s, copy) in zip(strips, changed) {
            guard let copy else { continue }
            s.ref = copy
            jobs.append((s, copy))
            // Moving: over to the fast encoder, which starts with a keyframe.
            s.changes = s.changes.filter { t0 - $0 < Self.motionWindow } + [t0]
            s.lastChange = t0
            if s.isSharp, s.changes.count >= Self.motionChanges {
                s.isSharp = false
                keys.insert(s.index)
                statToFast += 1
            }
        }
        guard !jobs.isEmpty else { return }
        start(jobs, keys: keys, started: t0, captured: captured)
    }

    /// Strips that have stopped moving, sent again from the sharp encoder: on Wi-Fi one at a
    /// time, and only while nothing else is waiting to go out.
    private func sharpen() {
        guard !strips.isEmpty, frames.isEmpty, pending == nil, networkIdle?() ?? true else { return }
        let now = CACurrentMediaTime()
        var jobs: [(Strip, CVPixelBuffer)] = []
        for s in strips where !s.isSharp && s.sharp != nil && now - s.lastChange >= Self.stillBeforeSharpen {
            guard let ref = s.ref else { continue }
            s.isSharp = true
            s.changes = []
            jobs.append((s, ref))
            if wifi { break }
        }
        guard !jobs.isEmpty else { return }
        statSharpened += jobs.count
        start(jobs, keys: Set(jobs.map { $0.0.index }), started: now, captured: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    private func start(_ jobs: [(Strip, CVPixelBuffer)], keys: Set<Int>, started t0: Double, captured: CMTime) {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        statWait += (now - captured).seconds
        statPrep += CACurrentMediaTime() - t0
        let frame = Frame(started: t0, remaining: jobs.count)
        frames.append(frame)
        let gen = generation
        for (s, pixels) in jobs {
            let props = keys.contains(s.index) ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
            let session = s.isSharp ? s.sharp ?? s.session : s.session
            let status = VTCompressionSessionEncodeFrame(
                session, imageBuffer: pixels, presentationTimeStamp: now, duration: .invalid,
                frameProperties: props, infoFlagsOut: nil
            ) { [weak self] status, _, out in
                let encoded = CACurrentMediaTime()
                self?.queue.async {
                    if status != noErr { self?.complain("encoding", status) }
                    self?.finished(s, frame, gen, status == noErr ? out : nil, captured: captured.seconds, encoded: encoded)
                }
            }
            #if arch(x86_64)
            // Intel's encoder keeps a frame back until the next one arrives, and here the next
            // one is not sent until this one is out: ask for it now.
            if status == noErr {
                DispatchQueue.global(qos: .userInteractive).async {
                    VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                }
            }
            #endif
            if status != noErr {
                queue.async { [self] in complain("starting a frame", status); finished(s, frame, gen, nil, captured: captured.seconds, encoded: CACurrentMediaTime()) }
            }
        }
    }

    private func finished(_ s: Strip, _ frame: Frame, _ gen: Int, _ out: CMSampleBuffer?, captured: Double, encoded: Double) {
        guard gen == generation else { return }
        var payload = Data(count: videoHeaderSize)
        payload.withUnsafeMutableBytes {
            $0.storeBytes(of: captured, toByteOffset: 0, as: Float64.self)
            $0.storeBytes(of: encoded, toByteOffset: 8, as: Float64.self)
            $0[16] = UInt8(s.index)
        }
        if let out, let block = out.dataBuffer {
            let attachments = CMSampleBufferGetSampleAttachmentsArray(out, createIfNecessary: false) as? [[CFString: Any]]
            let isKey = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
            if isKey, let fd = out.formatDescription, let message = formatMessage(s, fd) { frame.messages.append((.format, message)) }
            let len = CMBlockBufferGetDataLength(block)
            payload.count = videoHeaderSize + len
            payload.withUnsafeMutableBytes {
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len, destination: $0.baseAddress! + videoHeaderSize)
            }
            statStrips += 1
            statBytes += len
        } else {
            s.ref = nil   // not sent: encode this strip again next time
        }
        frame.messages.append((.video, payload))
        frame.remaining -= 1

        // Send every finished frame at the head of the line, in order.
        while let f = frames.first, f.remaining == 0 {
            frames.removeFirst()
            if let i = f.messages.lastIndex(where: { $0.0 == .video }) {
                f.messages[i].1[16 + 1] = 1   // the client shows a frame's strips together, when the last arrives
            }
            for (type, data) in f.messages { send?(type, data) }
            statFrames += 1
            statEncode += encoded - f.started
        }

        let now = CACurrentMediaTime(), dt = now - statSince
        if dt >= 5, statFrames > 0 {
            let n = Double(statFrames)
            print(String(format: "%dx%d %@: %.0f fps, %.1f of %d strips per frame, wait %.1f ms, compare+copy %.1f ms, encode %.1f ms, %.1f Mbps, %d skipped, %d sharpened, %d to fast",
                         width, height, format == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange ? "4:4:4" : "4:2:0", n / dt, Double(statStrips) / n, strips.count, statWait / n * 1000, statPrep / n * 1000,
                         statEncode / n * 1000, Double(statBytes) * 8 / dt / 1e6, statSkipped, statSharpened, statToFast))
            statFrames = 0; statStrips = 0; statSkipped = 0; statBytes = 0; statSharpened = 0; statToFast = 0
            statPrep = 0; statEncode = 0; statWait = 0; statSince = now
        }
        pump()
    }

    /// `.format` payload: strip, strip count, full width, full height, strip y, strip height
    /// (u8, u8, then u16 big-endian), then the parameter sets (u8 count, u16 length + bytes each).
    private func formatMessage(_ s: Strip, _ fd: CMFormatDescription) -> Data? {
        var d = Data([UInt8(s.index), UInt8(strips.count)])
        for v in [width, height, s.y, s.h] { d.append(UInt8(v >> 8)); d.append(UInt8(v & 0xff)) }
        var count = 0
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        d.append(UInt8(count))
        for i in 0..<count {
            var p: UnsafePointer<UInt8>?
            var n = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            guard let p else { return nil }
            d.append(UInt8(n >> 8)); d.append(UInt8(n & 0xff))
            d.append(p, count: n)
        }
        return d
    }

    // The frame is locked by the caller. Brightness is one plane, `width` bytes a row; colour
    // the other, `width` bytes a row at half height (4:2:0) or twice that at full height (4:4:4).

    private func same(_ frame: CVPixelBuffer, _ ref: CVPixelBuffer, _ s: Strip) -> Bool {
        CVPixelBufferLockBaseAddress(ref, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(ref, .readOnly) }
        for (plane, (bytes, shift)) in planes.enumerated() {
            guard let a = CVPixelBufferGetBaseAddressOfPlane(frame, plane),
                  let b = CVPixelBufferGetBaseAddressOfPlane(ref, plane) else { return false }
            let aRow = CVPixelBufferGetBytesPerRowOfPlane(frame, plane), bRow = CVPixelBufferGetBytesPerRowOfPlane(ref, plane)
            let y0 = s.y >> shift
            for r in 0..<(s.h >> shift) where memcmp(a + (y0 + r) * aRow, b + r * bRow, bytes) != 0 { return false }
        }
        return true
    }

    private func copyStrip(_ frame: CVPixelBuffer, _ s: Strip) -> CVPixelBuffer? {
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, s.pool, &out)
        guard let out else { return nil }
        CVBufferPropagateAttachments(frame, out)   // colour space tags
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        for (plane, (bytes, shift)) in planes.enumerated() {
            guard let a = CVPixelBufferGetBaseAddressOfPlane(frame, plane),
                  let b = CVPixelBufferGetBaseAddressOfPlane(out, plane) else { return nil }
            let aRow = CVPixelBufferGetBytesPerRowOfPlane(frame, plane), bRow = CVPixelBufferGetBytesPerRowOfPlane(out, plane)
            let y0 = s.y >> shift
            for r in 0..<(s.h >> shift) { memcpy(b + r * bRow, a + (y0 + r) * aRow, bytes) }
        }
        return out
    }
}

/// The current connection, readable from any queue.
final class ConnBox {
    private let lock = NSLock()
    private var conn: Conn?
    func set(_ c: Conn?) { lock.lock(); conn = c; lock.unlock() }
    func get() -> Conn? { lock.lock(); defer { lock.unlock() }; return conn }
}
