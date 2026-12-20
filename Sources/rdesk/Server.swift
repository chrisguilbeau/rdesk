import AppKit
import CVirtualDisplay
import CoreAudio
import IOKit.pwr_mgt
import Network
import ScreenCaptureKit
import VideoToolbox

/// A virtual display the size of the client's screen, with the built-in panel mirroring it,
/// so the whole desktop takes the client's resolution. Uses the private CGVirtualDisplay API
/// (as DeskPad and BetterDisplay do). Use from the main queue.
final class VirtualScreen {
    private var display: CGVirtualDisplay?
    private(set) var size = ScreenSize()
    var id: CGDirectDisplayID? { display?.displayID }

    /// Calls `done` with the display to capture, or nil if it could not be set up.
    func start(_ wanted: ScreenSize, done: @escaping (CGDirectDisplayID?) -> Void) {
        var s = wanted
        s.sound = true; s.maxWidth = 0   // neither changes the display
        if s == size, let id { return done(id) }
        stop()
        let w = UInt32(s.width), h = UInt32(s.height), k: UInt32 = s.hiDPI ? 2 : 1
        let desc = CGVirtualDisplayDescriptor()
        desc.setDispatchQueue(DispatchQueue.main)
        desc.name = "rdesk"
        desc.maxPixelsWide = w * k
        desc.maxPixelsHigh = h * k
        desc.sizeInMillimeters = CGSize(width: 597, height: 597 * Double(h) / Double(w))
        desc.vendorID = 0x5244   // "RD"
        desc.productID = w
        desc.serialNum = h
        desc.terminationHandler = { _, _ in }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = s.hiDPI ? 1 : 0
        // Offer the size both as points and as pixels, then select the exact mode below.
        settings.modes = [
            CGVirtualDisplayMode(width: w * k, height: h * k, refreshRate: 60),
            CGVirtualDisplayMode(width: w, height: h, refreshRate: 60),
        ]
        guard let d = CGVirtualDisplay(descriptor: desc), d.apply(settings) else { return done(nil) }
        display = d
        size = s
        // The new display comes online asynchronously.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
            guard let id, size == s else { return done(nil) }
            let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
            let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
            if let m = modes.first(where: { $0.width == s.width && $0.pixelWidth == s.width * Int(k) }) {
                CGDisplaySetDisplayMode(id, m, nil)
            }
            mirrorOthers(onto: id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { done(id) }
        }
    }

    func stop() {
        guard display != nil else { return }
        mirrorOthers(onto: kCGNullDirectDisplay)
        display = nil
        size = ScreenSize()
    }

    /// Makes every other display mirror `master` (kCGNullDirectDisplay undoes it).
    private func mirrorOthers(onto master: CGDirectDisplayID) {
        var n: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetOnlineDisplayList(n, &ids, &n)
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
        for d in ids.prefix(Int(n)) where d != id { CGConfigureDisplayMirrorOfDisplay(cfg, d, master) }
        CGCompleteDisplayConfiguration(cfg, .forSession)
    }
}

/// Shares the main display: captures screen + system audio, sends them to one
/// client, and plays back the client's mouse, keyboard and clipboard.
final class Server: NSObject, SCStreamOutput, SCStreamDelegate {
    private let q = DispatchQueue(label: "rdesk.server")
    /// Video budget in bits a second for the fast encoders: modest over Wi-Fi, generous over a cable (Thunderbolt,
    /// Ethernet), where the line is never what limits the picture.
    private var bitrate = 20_000_000
    private var wifi = true
    /// The sharp encoders' quality, by budget: on a slower link a little lower, as a sharp page
    /// costs more bytes.
    private var quality: Double { Self.quality(for: bitrate) }
    private var full444 = false   // 4:4:4 colour: this Mac's encoder and the viewer's decoder both can
    static func quality(for bitrate: Int) -> Double {
        switch bitrate {
        case ..<8_000_000: 0.6
        case ..<40_000_000: 0.7
        case ..<150_000_000: 0.8
        default: 0.85
        }
    }
    // Fitting the budget to the link, from the viewer's reports (viewers before 0.5 send none,
    // and keep the starting budget).
    private var lastReport: (bytes: UInt64, at: Double)?
    private var slowReports = 0
    private var budgetChanged = 0.0
    private var ceiling = (rate: 0.0, until: 0.0)   // where the link last filled up, remembered a while
    // Widest video sent; the client can ask for another. Full resolution by default: on an M1,
    // a whole-screen change encodes in about 26 ms at 5120 wide, the same as at 3840.
    private var maxWidth = Double(fullResolution)
    private var sound = true   // the client wants this Mac's sound (and sends its microphone)
    private var defaultMaxWidth: Double {
        let v = UserDefaults.standard.integer(forKey: "maxWidth")
        return Double(v > 0 ? v : fullResolution)
    }
    private let cursorTimer = DispatchSource.makeTimerSource(queue: .main)
    private var lastCursor: Data?
    private let video = StripEncoder()
    private var awake: IOPMAssertionID = 0   // held while a client is connected
    private let link = ConnBox()   // the connection, for the video queue
    private let virtualScreen = VirtualScreen()
    private var target: CGDirectDisplayID?   // display to share; nil = main
    private var listener: NWListener?
    private var quicListener: NWListener?
    private var conn: Conn?
    private var stream: SCStream?
    private var starting = false
    private var displayID = CGMainDisplayID()
    private var clip: ClipboardSync?
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private var micOut: AudioPlayer?   // where the client's microphone is played; nil = nowhere
    private var systemAudio: AnyObject?   // while set, this Mac's sound goes to the client instead of its speakers
    private var micTap: AnyObject?     // keeps the "rdesk Microphone" device alive
    private(set) var port: UInt16 = 5999
    private var key = Data()
    private(set) var client: String?   // address of the connected client
    var onChange: (() -> Void)?        // the client connected or disconnected, or sharing failed
    /// Called when the port cannot be used, after a few tries.
    var onFailure: ((String) -> Void)?
    private var prepared = false

    func start(port: UInt16, key: Data) throws {
        self.port = port
        self.key = key
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            print("! Screen Recording permission is needed (System Settings > Privacy & Security). Grant it, then restart the server.")
        }
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(prompt) {
            print("! Accessibility permission is needed for mouse and keyboard control. Grant it, then restart the server.")
        }

        video.send = { [link] type, data in link.get()?.sendVideo(type, data) }
        video.backlogged = { [link, unowned self] in (link.get()?.backlog ?? 0) > bitrate / 8 / 8 }
        video.networkIdle = { [link] in (link.get()?.backlog ?? 0) < 32_000 }

        clip = ClipboardSync { [unowned self] text in
            q.async { self.conn?.send(.clip, Data(text.utf8)) }
        }
        if !prepared { prepare() }
        try listen(triesLeft: 5)
        q.async { self.setUpMicrophone() }

        DispatchQueue.global().async { print(VideoChecks.encoder.summary) }
        print("rdesk server listening on port \(port), network \(NetworkKey.fingerprint(key))")
        print("connect from a Mac with the same network key:")
        for ip in localIPs() { print("  rdesk client \(ip)" + (port == 5999 ? "" : " \(port)")) }
    }

    /// Stops sharing: drops the client, the listener and the virtual microphone. `start` works again after.
    func stop() {
        q.sync {
            conn?.close()
            listener?.cancel()
            listener = nil
            quicListener?.cancel()
            quicListener = nil
            micTap = nil
            micOut = nil
        }
        clip = nil
        print("rdesk server stopped")
    }

    private func prepare() {
        prepared = true
        // The client draws the cursor itself, so it never lags; tell it when the shape changes.
        cursorTimer.schedule(deadline: .now(), repeating: 1.0 / 30)
        cursorTimer.setEventHandler { [unowned self] in
            guard client != nil, let c = NSCursor.currentSystem, let key = c.image.tiffRepresentation,
                  key != lastCursor else { return }
            lastCursor = key
            // Send one bitmap at 2x plus its size in points, so the client draws it at exactly this size.
            let size = c.image.size
            guard size.width >= 1, size.height >= 1, size.width <= 256, size.height <= 256,
                  let bitmap = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
            bitmap.size = size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            c.image.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
            var d = Data()
            for v in [c.hotSpot.x, c.hotSpot.y, size.width, size.height] {
                withUnsafeBytes(of: Float32(v)) { d.append(contentsOf: $0) }
            }
            d.append(png)
            q.async { self.conn?.send(.cursor, d) }
        }
        cursorTimer.resume()
    }

    private func listen(triesLeft: Int) throws {
        let listener = try NWListener(using: netParams(key: key), on: NWEndpoint.Port(rawValue: port)!)
        self.listener = listener
        // The network's fingerprint goes with the name, so viewers list only the Macs in their network.
        listener.service = NWListener.Service(name: Host.current().localizedName, type: bonjourType, domain: nil,
                                              txtRecord: NWTXTRecord(["net": NetworkKey.fingerprint(key)]))
        listener.serviceRegistrationUpdateHandler = { change in
            if case .add(let e) = change { print("advertised as \(e)") }
        }
        listener.stateUpdateHandler = { [unowned self, unowned listener] state in
            if case .waiting(let e) = state { print("listener waiting: \(e)") }
            guard case .failed(let e) = state, self.listener === listener else { return }
            listener.cancel()
            print("cannot listen on port \(port): \(e)")
            guard triesLeft > 0 else {
                self.listener = nil
                onFailure?("\(e)")
                return
            }
            // The port may still be closing from a moment ago.
            q.asyncAfter(deadline: .now() + 1) { [self] in
                guard self.listener === listener else { return }
                try? listen(triesLeft: triesLeft - 1)
            }
        }
        listener.newConnectionHandler = { [unowned self] nc in
            let c = Conn(nc)
            c.onReady = { [unowned self] in self.adopt(c) }
            watch(c)
            c.start(queue: q)
        }
        listener.start(queue: q)
        // RDESK_NO_QUIC=1: TCP only, as an older rdesk (for testing the viewer's fallback).
        if quicListener == nil, ProcessInfo.processInfo.environment["RDESK_NO_QUIC"] == nil { listenQuic() }
    }

    /// When a viewer's connection ends: if it was the one in use, stop sharing to it.
    private func watch(_ c: Conn) {
        c.onClose = { [unowned self] reason in
            guard self.conn === c else { return }   // also drops failed handshakes
            print("client disconnected (\(reason))")
            self.conn = nil
            self.link.set(nil)
            self.keepAwake(false)
            self.client = nil
            self.onChange?()
            self.stopCapture()
            DispatchQueue.main.async { self.virtualScreen.stop() }
        }
    }

    /// QUIC on the same port number (UDP). Without it, viewers fall back to TCP.
    private func listenQuic() {
        guard let params = Quic.parameters(key: key), let flowOptions = Quic.options(key: key, datagram: true),
              let l = try? NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!) else {
            print("QUIC: cannot listen; viewers will use TCP")
            return
        }
        quicListener = l
        l.stateUpdateHandler = { state in
            if case .failed(let e) = state { print("QUIC: \(e); viewers will use TCP") }
        }
        l.newConnectionGroupHandler = { [unowned self] g in
            var conn: Conn?
            g.setReceiveHandler { _, _, _ in }
            g.newConnectionHandler = { [unowned self] stream in
                guard conn == nil else { return stream.cancel() }   // one stream per viewer
                let c = Conn(stream: stream, group: g)
                conn = c
                c.onReady = { [unowned self] in
                    if let flow = NWConnection(from: g, using: flowOptions) {
                        flow.stateUpdateHandler = { [weak c] state in
                            guard case .ready = state else { return }
                            let size = (flow.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata)?.usableDatagramFrameSize ?? 1100
                            c?.attachDatagrams(flow, size: Int(size))
                        }
                        flow.start(queue: q)
                    }
                    self.adopt(c)
                }
                self.watch(c)
                c.start(queue: q)
            }
            g.stateUpdateHandler = { state in
                switch state {
                case .failed, .cancelled: conn?.close()
                default: break
                }
            }
            g.start(queue: q)
        }
        l.start(queue: q)
    }

    /// Removes what would otherwise outlive the process (the virtual microphone device).
    func shutdown() {
        systemAudio = nil
        let done = DispatchSemaphore(value: 0)
        q.async {
            self.micTap = nil
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)   // never hang on the way out
    }

    /// While a client is connected the screen must stay on (a sleeping display is not drawn,
    /// so there would be nothing to capture), and connecting wakes it, lid open or closed.
    private func keepAwake(_ on: Bool) {
        if awake != 0 { IOPMAssertionRelease(awake) }
        awake = 0
        guard on else { return }
        let reason = "rdesk client connected" as CFString
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &awake)
        var activity: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity(reason, kIOPMUserActiveLocal, &activity)
    }

    private func adopt(_ c: Conn) {
        if let old = conn {
            old.onClose = nil
            old.close()
        }
        conn = c
        link.set(c)
        keepAwake(true)
        print("client connected: \(c.c.endpoint) over \(c.transport)")
        client = "\(c.c.endpoint)".split(separator: ":").first.map(String.init) ?? "client"
        onChange?()
        DispatchQueue.main.async { self.lastCursor = nil }
        c.onMessage = { [unowned self] type, data in
            switch type {
            case .input:
                if let e = try? JSONDecoder().decode(InputEvent.self, from: data) { self.inject(e) }
            case .clip:
                self.clip?.apply(String(decoding: data, as: UTF8.self))
            case .size:
                let size = (try? JSONDecoder().decode(ScreenSize.self, from: data)) ?? ScreenSize()
                self.stopCapture()
                self.sound = size.sound
                let wireless = c.c.currentPath?.usesInterfaceType(.wifi) ?? true
                self.wifi = wireless
                self.bitrate = wireless ? 20_000_000 : 300_000_000
                self.lastReport = nil
                self.slowReports = 0
                print("link: \(wireless ? "Wi-Fi" : "cable"), up to \(self.bitrate / 1_000_000) Mbps")
                self.maxWidth = size.maxWidth > 0 ? Double(size.maxWidth) : self.defaultMaxWidth
                self.full444 = size.full444 == true && VideoChecks.encoder.full444
                DispatchQueue.main.async {
                    // No display is this big; converting a wild number below would crash.
                    let sane = 1...16384
                    guard sane.contains(size.width), sane.contains(size.height) else {
                        self.virtualScreen.stop()
                        return self.q.async { self.target = nil; self.startCapture() }
                    }
                    self.virtualScreen.start(size) { id in
                        if id == nil { print("could not create a \(size.width)x\(size.height) display; sharing the main display") }
                        self.q.async { self.target = id; self.startCapture() }
                    }
                }
            case .keyReq:
                self.video.requestKeyframe(strip: data.first.map(Int.init))
            case .ping:
                var d = data.prefix(8)
                d.append(float64: CACurrentMediaTime())
                c.send(.pong, d)
                if let r = LinkReport(data.dropFirst(8)) { self.linkReport(r) }
            case .mic:
                guard self.sound, self.stream != nil else { return }   // not while the display is being set up
                self.micOut?.play(data)
            default: break
            }
        }
    }

    // MARK: Capture

    private func startCapture() {
        guard conn != nil, stream == nil, !starting else { return }
        starting = true
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [self] content, error in
            q.async { [self] in
                starting = false
                guard conn != nil else { return }
                guard let displays = content?.displays,
                      let d = displays.first(where: { $0.displayID == target ?? CGMainDisplayID() }) ?? displays.first else {
                    print("screen capture unavailable: \(error?.localizedDescription ?? "no display")")
                    conn?.close()
                    return
                }
                displayID = d.displayID
                let filter = SCContentFilter(display: d, excludingWindows: [])
                var scale = Double(filter.pointPixelScale)
                if Double(d.width) * scale > maxWidth { scale = maxWidth / Double(d.width) }
                let w = Int(Double(d.width) * scale) & ~1, h = Int(Double(d.height) * scale) & ~1

                let cfg = SCStreamConfiguration()
                cfg.width = w
                cfg.height = h
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
                let format = full444 ? kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                cfg.pixelFormat = format
                cfg.showsCursor = false
                cfg.queueDepth = 4
                // Sound: preferably through a tap, which also silences this Mac's speakers while
                // the client listens. Failing that, ScreenCaptureKit, which leaves them playing.
                if !sound {
                    // The client did not ask for sound: it keeps playing here.
                } else if #available(macOS 14.2, *), let tap = SystemAudioTap(handler: { [weak self] pcm in
                    self?.q.async {
                        guard let self, let conn = self.conn, conn.backlog < self.bitrate / 8 / 4 else { return }
                        conn.send(.audio, pcm)
                    }
                }) {
                    systemAudio = tap
                    DispatchQueue.global().async { tap.start() }
                } else {
                    cfg.capturesAudio = true
                    cfg.sampleRate = 48000
                    cfg.channelCount = 2
                    cfg.excludesCurrentProcessAudio = true
                }

                guard video.queue.sync(execute: { video.configure(width: w, height: h, format: format, bitrate: bitrate, quality: quality, wifi: wifi) }) else {
                    conn?.close()
                    return
                }
                let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                do {
                    try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: video.queue)
                    if cfg.capturesAudio { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: q) }
                } catch {
                    print("capture setup failed: \(error)")
                    conn?.close()
                    return
                }
                stream = s
                s.startCapture { [self] error in
                    guard let error else { return print("sharing \(w)x\(h)\(format == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange ? " in 4:4:4 colour" : "")") }
                    print("capture failed: \(error.localizedDescription)")
                    q.async {
                        guard self.full444, self.stream === s else { self.conn?.close(); return }
                        // Perhaps not in 4:4:4: try again in 4:2:0.
                        self.full444 = false
                        self.stopCapture()
                        self.startCapture()
                    }
                }
            }
        }
    }

    /// Video held up in the network for a while: the budget drops to what is getting through.
    /// Little held up while the budget is being used: it rises, up to 400 Mbps.
    private func linkReport(_ r: LinkReport) {
        let now = CACurrentMediaTime()
        defer { lastReport = (r.bytes, now) }
        guard let last = lastReport, now - last.at > 0.1, r.bytes >= last.bytes else { return }
        let rate = Double(r.bytes - last.bytes) * 8 / (now - last.at)
        slowReports = r.queueMs > 25 ? slowReports + 1 : 0
        let budget = Double(bitrate)
        var next = budget
        if slowReports >= 2, now - budgetChanged > 0.5 {
            // At most 30% a step: in a Wi-Fi stall little arrives, which says nothing of the link.
            next = max(2e6, budget * 0.7, min(budget * 0.85, rate * 0.9))
            if rate > 0.6 * budget { ceiling = (rate, now + 30) }   // full, not stalled
        } else if r.queueMs < 5, rate > 0.6 * budget, now - budgetChanged > 0.5 {
            next = min(400e6, budget * 1.15)
            // Not straight back into the wall: stay under where the link filled up, for a while.
            if now < ceiling.until { next = max(budget, min(next, ceiling.rate * 0.7)) }
        }
        guard next != budget else { return }
        budgetChanged = now
        let oldQuality = quality
        bitrate = Int(next)
        if next < budget {   // rises are routine; drops say something about the link
            print(String(format: "link: %.0f Mbps arriving, %.0f ms held up: budget down to %.0f Mbps", rate / 1e6, r.queueMs, next / 1e6))
        }
        video.setBitrate(bitrate)
        if quality != oldQuality {
            print(String(format: "link: budget %.0f Mbps, sharp quality %.2f", next / 1e6, quality))
            video.setQuality(quality)
        }
    }

    private func stopCapture() {
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        systemAudio = nil   // the speakers play again
        video.queue.sync { video.reset() }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        print("capture stopped: \(error.localizedDescription)")
        q.async { self.conn?.close() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:   // on the video queue
            guard let pixels = sb.imageBuffer,
                  let info = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
            video.submit(pixels, at: sb.presentationTimeStamp)
        case .audio:    // on q; only used when the audio tap is unavailable
            guard let conn, conn.backlog < bitrate / 8 / 4 else { return }
            sendAudio(sb)
        default: break
        }
    }

    private func sendAudio(_ sb: CMSampleBuffer) {
        let n = sb.numSamples
        guard n > 0 else { return }
        var out = Data(count: n * 4)
        var silent = true
        func s16(_ x: Float32) -> Int16 {
            if x != 0 { silent = false }
            return Int16(max(-1, min(1, x)) * 32767)
        }
        try? sb.withAudioBufferList { abl, _ in
            out.withUnsafeMutableBytes { raw in
                let o = raw.bindMemory(to: Int16.self)
                if abl.count >= 2, let l = abl[0].mData, let r = abl[1].mData {   // planar
                    let lf = l.assumingMemoryBound(to: Float32.self), rf = r.assumingMemoryBound(to: Float32.self)
                    for i in 0..<n { o[2 * i] = s16(lf[i]); o[2 * i + 1] = s16(rf[i]) }
                } else if abl.count == 1, let m = abl[0].mData {                  // interleaved
                    let ch = max(1, Int(abl[0].mNumberChannels)), f = m.assumingMemoryBound(to: Float32.self)
                    for i in 0..<n { o[2 * i] = s16(f[i * ch]); o[2 * i + 1] = s16(f[i * ch + (ch > 1 ? 1 : 0)]) }
                }
            }
        }
        if !silent { conn?.send(.audio, out) }
    }

    // MARK: Microphone

    /// Apps on this Mac (Slack...) hear the client's microphone through a virtual input device:
    /// the built-in "rdesk Microphone" where macOS allows it, otherwise BlackHole if installed.
    /// With neither, the microphone is dropped rather than played on the speakers.
    private func setUpMicrophone() {
        if let (id, name) = outputDevice(named: "BlackHole") {
            print("client microphone -> \(name): select it as the microphone in your apps")
            micOut = AudioPlayer(channels: 1, device: id)
            return
        }
        guard #available(macOS 14.2, *) else { return print("client microphone: needs macOS 14.2 or BlackHole") }
        let player = AudioPlayer(channels: 1)
        player.prepare()
        q.asyncAfter(deadline: .now() + 1.5) { [self] in
            guard listener != nil else { return }   // sharing was switched off meanwhile
            guard let tap = TapMicrophone() else { return print("client microphone: unavailable") }
            micTap = tap
            micOut = player
            print("client microphone -> \(TapMicrophone.name): select it as the microphone in your apps")
            let log = UserDefaults.standard.bool(forKey: "micTest")
            DispatchQueue.global().async { tap.listen(log: log) }
        }
    }

    private func outputDevice(named part: String) -> (AudioDeviceID, String)? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return nil }
        for id in ids {
            var nameAddr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                      mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
            var name: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSize, &name) == noErr,
                  let n = name?.takeRetainedValue() as String?, n.localizedCaseInsensitiveContains(part) else { continue }
            var outAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                     mScope: kAudioDevicePropertyScopeOutput,
                                                     mElement: kAudioObjectPropertyElementMain)
            var outSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(id, &outAddr, 0, nil, &outSize) == noErr, outSize > 0 { return (id, n) }
        }
        return nil
    }

    // MARK: Input

    private func inject(_ e: InputEvent) {
        let b = CGDisplayBounds(displayID)
        let p = CGPoint(x: b.minX + min(e.x * b.width, b.width - 1), y: b.minY + min(e.y * b.height, b.height - 1))
        let buttons: [CGMouseButton] = [.left, .right, .center]
        let types: [String: [CGEventType]] = [
            "down": [.leftMouseDown, .rightMouseDown, .otherMouseDown],
            "up": [.leftMouseUp, .rightMouseUp, .otherMouseUp],
            "drag": [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged],
        ]
        let i = min(max(e.b, 0), 2)
        var ev: CGEvent?
        switch e.t {
        case "move":
            ev = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
        case "down", "up", "drag":
            ev = CGEvent(mouseEventSource: eventSource, mouseType: types[e.t]![i], mouseCursorPosition: p, mouseButton: buttons[i])
            ev?.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, e.clicks)))
        case "scroll":
            func pixels(_ v: Double) -> Int32 { Int32(max(-100_000, min(100_000, v))) }
            ev = CGEvent(scrollWheelEvent2Source: eventSource, units: .pixel, wheelCount: 2,
                         wheel1: pixels(e.dy), wheel2: pixels(e.dx), wheel3: 0)
        case "key":
            guard let code = CGKeyCode(exactly: e.code) else { return }
            ev = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: e.down)
        default: break
        }
        ev?.flags = CGEventFlags(rawValue: e.flags)
        ev?.post(tap: .cghidEventTap)
    }
}
