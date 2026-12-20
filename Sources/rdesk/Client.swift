import AVFoundation
import AppKit
import CVirtualDisplay
import Network
import VideoToolbox

/// Shows the remote screen: one layer per video strip, stacked top to bottom.
final class VideoView: NSView {
    private var stripLayers: [Int: CALayer] = [:]
    private var rows: [Int: (y: Int, h: Int)] = [:]
    private var shown: [Int: CVPixelBuffer] = [:]   // kept alive while on screen
    private(set) var videoSize = NSSize.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        let root = CALayer()
        root.backgroundColor = NSColor.black.cgColor
        layer = root
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Declares where a strip sits in a video of the given size (pixels, y from the top).
    func setStrip(_ index: Int, y: Int, h: Int, videoSize size: NSSize) {
        if size != videoSize {
            stripLayers.values.forEach { $0.removeFromSuperlayer() }
            stripLayers = [:]; rows = [:]; shown = [:]
            videoSize = size
        }
        rows[index] = (y, h)
        if stripLayers[index] == nil {
            let l = CALayer()
            l.contentsGravity = .resize
            l.isOpaque = true
            layer?.addSublayer(l)
            stripLayers[index] = l
        }
        relayout()
    }

    /// Puts a frame's decoded strips on screen together.
    func present(_ images: [Int: CVPixelBuffer]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, image) in images {
            stripLayers[index]?.contents = CVPixelBufferGetIOSurface(image)?.takeUnretainedValue()
            shown[index] = image
        }
        CATransaction.commit()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        relayout()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        relayout()
    }

    private func relayout() {
        guard videoSize.width > 0, videoSize.height > 0 else { return }
        let r = AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
        let k = r.height / videoSize.height
        let scale = window?.backingScaleFactor ?? 2
        // Edges land on whole screen pixels, so neighbouring strips meet without a seam.
        func snap(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, l) in stripLayers {
            guard let row = rows[index] else { continue }
            let top = snap(r.maxY - CGFloat(row.y) * k), bottom = snap(r.maxY - CGFloat(row.y + row.h) * k)
            l.frame = CGRect(x: snap(r.minX), y: bottom, width: snap(r.maxX) - snap(r.minX), height: top - bottom)
        }
        CATransaction.commit()
    }

    /// The remote Mac's current cursor, drawn locally so it moves without any delay.
    var cursor = NSCursor.arrow {
        didSet {
            window?.invalidateCursorRects(for: self)
            if let w = window, w.isKeyWindow, bounds.contains(convert(w.mouseLocationOutsideOfEventStream, from: nil)) {
                cursor.set()
            }
        }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }
}

/// Plays 48 kHz Int16 interleaved PCM as it arrives. Survives audio hardware changes
/// (headphones plugged in, displays appearing) by restarting itself.
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private let channels: Int
    private let lock = NSLock()
    private var queued = 0
    private var retryAt = 0.0

    /// `device` nil plays on the default output.
    init(channels: Int = 2, device: AudioDeviceID? = nil) {
        self.channels = channels
        format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: AVAudioChannelCount(channels))!
        RDTry { [self] in
            if var id = device, let unit = engine.outputNode.audioUnit {
                AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                     &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            }
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
        }
    }

    /// Starts playing (silence) now, without waiting for the first sound.
    func prepare() { _ = ready() }

    /// Starts or restarts playback if needed, at most once a second.
    private func ready() -> Bool {
        if engine.isRunning && node.isPlaying { return true }
        let now = CACurrentMediaTime()
        guard now >= retryAt else { return false }
        retryAt = now + 1
        lock.lock(); queued = 0; lock.unlock()
        return RDTry { [self] in
            if !engine.isRunning { try? engine.start() }
            if engine.isRunning { node.play() }
        } && engine.isRunning && node.isPlaying
    }

    func play(_ d: Data) {
        let frames = d.count / (2 * channels)
        guard frames > 0, ready(),
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let ch = buf.floatChannelData else { return }
        lock.lock()
        let late = queued > 9600   // more than 0.2 s waiting: drop to catch up
        if !late { queued += frames }
        lock.unlock()
        if late { return }
        buf.frameLength = AVAudioFrameCount(frames)
        d.withUnsafeBytes { raw in
            for i in 0..<frames {
                for c in 0..<channels {
                    ch[c][i] = Float(raw.loadUnaligned(fromByteOffset: 2 * (i * channels + c), as: Int16.self)) / 32768
                }
            }
        }
        RDTry { [self] in
            node.scheduleBuffer(buf) { [weak self] in
                guard let self else { return }
                self.lock.lock(); self.queued = max(0, self.queued - frames); self.lock.unlock()
            }
        }
    }
}

/// Captures the local microphone as 48 kHz mono Int16 PCM.
final class MicSender {
    private let engine = AVAudioEngine()

    func start(send: @escaping (Data) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { [self] ok in
            guard ok else { return print("! Microphone permission denied (System Settings > Privacy & Security > Microphone)") }
            let input = engine.inputNode
            let inFmt = input.outputFormat(forBus: 0)
            guard inFmt.sampleRate > 0,
                  let outFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 1, interleaved: true),
                  let conv = AVAudioConverter(from: inFmt, to: outFmt) else { return print("no microphone available") }
            input.installTap(onBus: 0, bufferSize: 960, format: inFmt) { buf, _ in
                let cap = AVAudioFrameCount(Double(buf.frameLength) * 48000 / inFmt.sampleRate) + 64
                guard let out = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return }
                var fed = false
                conv.convert(to: out, error: nil) { _, status in
                    if fed { status.pointee = .noDataNow; return nil }
                    fed = true
                    status.pointee = .haveData
                    return buf
                }
                guard out.frameLength > 0, let p = out.int16ChannelData else { return }
                send(Data(bytes: p[0], count: Int(out.frameLength) * 2))
            }
            do { try engine.start(); print("microphone on") } catch { print("microphone unavailable: \(error)") }
        }
    }

    func stop() {
        RDTry { [self] in
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }
}

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// One viewing session: connects, then shows the remote Mac and forwards input to it.
final class Client: NSObject, NSWindowDelegate {
    private let name: String, endpoint: NWEndpoint, key: Data, useMic: Bool
    private var fullScreen: Bool
    private var windowedFrame = NSRect.zero
    private let windowedStyle: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
    private let mic = MicSender()
    private var conn: Conn?
    private var window: NSWindow!
    private let view = VideoView(frame: NSRect(x: 0, y: 0, width: 960, height: 600))
    private let audio = AudioPlayer()
    private var clip: ClipboardSync?
    private var monitor: Any?
    private var formats: [Int: CMVideoFormatDescription] = [:]   // per strip
    private var decoders: [Int: VTDecompressionSession] = [:]
    private var frame: [Int: CVPixelBuffer] = [:]                 // strips decoded so far for the next frame
    private var keyRequestedAt = 0.0
    private var videoSize = NSSize.zero
    private var pressed = Set<Int>()
    private var ended = false
    private let maxWidth: Int   // widest video to ask for; 0 = the server's default
    private var capturing = false
    private let meter = LinkMeter()
    private var reportTimer: Timer?
    private var restoreFullScreen = false
    private var heldModifiers = Set<Int>()   // modifier keys the remote Mac thinks are down

    var onConnected: (() -> Void)?
    /// Called once, when the session is over, with the reason.
    var onEnd: ((String) -> Void)?

    /// The network link to connect over; nil lets macOS choose.
    var interface: NWInterface?

    init(name: String, endpoint: NWEndpoint, key: Data, mic: Bool, fullScreen: Bool, maxWidth: Int = 0) {
        self.maxWidth = maxWidth
        self.name = name; self.endpoint = endpoint; self.key = key
        self.fullScreen = fullScreen; useMic = mic
        super.init()
        DispatchQueue.global().async { _ = VideoChecks.decodes444 }   // ready by the time it's asked
    }

    /// Connects; the window appears once the server has accepted the network key.
    func start() {
        let c = Conn(to: endpoint, key: key, interface: interface)
        c.onReady = { [weak self] in self?.connected() }
        c.onMessage = { [weak self] type, data in self?.receive(type, data) }
        c.onClose = { [weak self] reason in self?.end(reason) }
        conn = c
        c.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            if let self, self.window == nil { self.end("could not reach \(self.name)") }
        }
    }

    private func connected() {
        print("connected to \(name) over \(conn?.transport ?? "?")")
        window = KeyWindow(contentRect: view.frame, styleMask: windowedStyle, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = "rdesk — \(name)"
        window.contentView = view
        window.acceptsMouseMovedEvents = true
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Full screen: ask the server for a desktop exactly the size of this screen.
        var size = ScreenSize(maxWidth: maxWidth, sound: useMic)
        if fullScreen, let screen = window.screen ?? NSScreen.main {
            size = ScreenSize(width: Int(screen.frame.width), height: Int(screen.frame.height),
                              hiDPI: screen.backingScaleFactor >= 2, maxWidth: maxWidth, sound: useMic)
            setFullScreen(true)
        }
        size.full444 = VideoChecks.decodes444
        if let d = try? JSONEncoder().encode(size) { conn?.send(.size, d) }

        clip = ClipboardSync { [weak self] text in self?.conn?.send(.clip, Data(text.utf8)) }
        if useMic { mic.start { [weak self] in self?.conn?.send(.mic, $0) } }

        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
            .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel,
            .keyDown, .keyUp, .flagsChanged,
        ]
        // Tell the server how the link is coping, so it can fit the video to it.
        reportTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, let conn = self.conn else { return }
            var d = Data()
            d.append(float64: CACurrentMediaTime())
            d.append(self.meter.report().data)
            conn.send(.ping, d)
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] e in
            guard let self else { return e }
            return self.handle(e)
        }
        onConnected?()
    }

    /// Brings the session's window forward.
    func show() {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    /// Ends the session and puts the screen back.
    func end(_ reason: String) {
        guard !ended else { return }
        ended = true
        print("disconnected: \(reason)")
        conn?.onClose = nil
        conn?.close()
        conn = nil
        reportTimer?.invalidate()
        reportTimer = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        clip = nil
        mic.stop()
        updateKeyCapture()
        NSApp.presentationOptions = []
        NSCursor.arrow.set()
        let h = onEnd
        onEnd = nil
        h?(reason)
        window?.orderOut(nil)
    }

    /// In full screen, system shortcuts (Cmd-Tab, Cmd-Space, Mission Control...) go to the
    /// remote Mac too. In a window they stay with this Mac.
    private func updateKeyCapture() {
        let want = !ended && fullScreen && window?.isKeyWindow == true
        guard want != capturing else { return }
        capturing = want
        _ = CGSSetGlobalHotKeyOperatingMode(CGSMainConnectionID(), want ? 1 : 0)
    }

    func windowDidBecomeKey(_ note: Notification) { updateKeyCapture() }
    func windowDidResignKey(_ note: Notification) {
        releaseModifiers()
        updateKeyCapture()
    }

    /// Focus left with keys still down (Ctrl-Option-Cmd-M, Cmd-Tab in a window...): let them go
    /// on the remote Mac, or they stay stuck there.
    private func releaseModifiers() {
        for code in heldModifiers { send(InputEvent(t: "key", code: code, down: false, flags: 0)) }
        heldModifiers.removeAll()
    }

    func windowDidDeminiaturize(_ note: Notification) {
        if restoreFullScreen { setFullScreen(true) }
        restoreFullScreen = false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        end("closed")
        return false
    }

    /// Full screen covers the whole screen, menu bar included; windowed is a normal window.
    private func setFullScreen(_ on: Bool) {
        fullScreen = on
        if on {
            guard let screen = window.screen ?? NSScreen.main else { return }
            windowedFrame = window.frame
            window.styleMask = [.borderless]
            NSApp.presentationOptions = [.hideDock, .hideMenuBar]
            window.setFrame(screen.frame, display: true)
        } else {
            NSApp.presentationOptions = []
            window.styleMask = windowedStyle
            window.title = "rdesk — \(name)"
            window.setFrame(windowedFrame, display: true)
        }
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        window.invalidateCursorRects(for: view)
        updateKeyCapture()
    }

    // MARK: Incoming

    private func receive(_ type: Msg, _ data: Data) {
        meter.received(data.count + 5, encodedAt: type == .video && data.count >= 16
            ? data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: Float64.self) } : nil)
        switch type {
        case .format: setFormat(data)
        case .video: showFrame(data)
        case .audio: if useMic { audio.play(data) }
        case .clip: clip?.apply(String(decoding: data, as: UTF8.self))
        case .cursor:
            guard data.count > 16, let image = NSImage(data: data.dropFirst(16)) else { return }
            let f = (0..<4).map { i in
                CGFloat(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4 * i, as: Float32.self) })
            }
            guard f.allSatisfy(\.isFinite), (1...256).contains(f[2]), (1...256).contains(f[3]) else { return }
            image.size = NSSize(width: f[2], height: f[3])   // points, same size as on the remote Mac
            view.cursor = NSCursor(image: image, hotSpot: NSPoint(x: f[0], y: f[1]))
        default: break
        }
    }

    private func setFormat(_ data: Data) {
        let b = [UInt8](data.prefix(formatHeaderSize))
        guard b.count == formatHeaderSize, let fd = hevcFormat(from: data.dropFirst(formatHeaderSize)) else { return }
        func u16(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }
        let strip = Int(b[0])
        let size = NSSize(width: u16(2), height: u16(4))
        guard size.width > 0, size.height > 0 else { return }
        formats[strip] = fd
        if let old = decoders[strip] { VTDecompressionSessionInvalidate(old) }
        var session: VTDecompressionSession?
        VTDecompressionSessionCreate(
            allocator: nil, formatDescription: fd, decoderSpecification: nil,
            imageBufferAttributes: [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &session)
        if let session { VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
        decoders[strip] = session
        view.setStrip(strip, y: u16(6), h: u16(8), videoSize: size)

        let dims = (width: Int32(size.width), height: Int32(size.height))
        guard size != videoSize else { return }
        videoSize = size
        print("video \(dims.width)x\(dims.height)")
        window.contentAspectRatio = size
        if fullScreen { return }
        // Show at native size if it fits, otherwise as large as the screen allows.
        let room = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? size
        let k = min(1 / window.backingScaleFactor, room.width * 0.92 / size.width, room.height * 0.92 / size.height)
        window.setContentSize(NSSize(width: size.width * k, height: size.height * k))
        window.center()
    }

    private func showFrame(_ data: Data) {
        guard data.count >= videoHeaderSize else { return }
        let strip = Int(data[data.startIndex + 16])
        let last = data[data.startIndex + 17] & 1 != 0
        if data.count > videoHeaderSize {
            var image: CVPixelBuffer?
            if let format = formats[strip], let decoder = decoders[strip],
               let sb = hevcSample(data.dropFirst(videoHeaderSize), format: format) {
                // No asynchronous flag: the handler runs before this call returns.
                VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { _, _, buffer, _, _ in
                    image = buffer
                }
            }
            if let image {
                frame[strip] = image
            } else if CACurrentMediaTime() - keyRequestedAt > 1 {   // lost track (e.g. after sleep): start over
                keyRequestedAt = CACurrentMediaTime()
                conn?.send(.keyReq, Data())
            }
        }
        if last {
            view.present(frame)
            frame.removeAll(keepingCapacity: true)
        }
    }

    // MARK: Outgoing input

    private func send(_ e: InputEvent) {
        if let d = try? JSONEncoder().encode(e) { conn?.send(.input, d) }
    }

    /// Returns nil to swallow the event locally.
    private func handle(_ e: NSEvent) -> NSEvent? {
        guard window.isKeyWindow else { return e }
        let flags = UInt64(e.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)

        // The only keys kept for this Mac: Ctrl-Option-Cmd-F toggles full screen, -M minimizes,
        // -Q disconnects. Everything else goes to the remote Mac.
        if e.type == .keyDown, e.modifierFlags.isSuperset(of: [.control, .option, .command]) {
            switch e.keyCode {
            case 3: setFullScreen(!fullScreen); return nil
            case 46:
                restoreFullScreen = fullScreen
                if fullScreen { setFullScreen(false) }
                window.miniaturize(nil)
                return nil
            case 12: end("disconnected"); return nil
            default: break
            }
        }

        switch e.type {
        case .keyDown, .keyUp:
            send(InputEvent(t: "key", code: Int(e.keyCode), down: e.type == .keyDown, flags: flags))
            return nil
        case .flagsChanged:
            let modifiers: [UInt16: NSEvent.ModifierFlags] = [
                56: .shift, 60: .shift, 59: .control, 62: .control, 58: .option, 61: .option,
                55: .command, 54: .command, 63: .function, 57: .capsLock,
            ]
            if let m = modifiers[e.keyCode] {
                let down = e.modifierFlags.contains(m)
                if down { heldModifiers.insert(Int(e.keyCode)) } else { heldModifiers.remove(Int(e.keyCode)) }
                send(InputEvent(t: "key", code: Int(e.keyCode), down: e.modifierFlags.contains(m), flags: flags))
            }
            return nil
        default: break
        }

        guard e.window === window else { return e }
        let p = view.convert(e.locationInWindow, from: nil)
        let r = AVMakeRect(aspectRatio: videoSize, insideRect: view.bounds)
        guard videoSize.width > 0, r.width > 0, r.height > 0 else { return e }
        let inside = r.contains(p)
        let x = min(max((p.x - r.minX) / r.width, 0), 1)
        let y = min(max(1 - (p.y - r.minY) / r.height, 0), 1)
        let b: Int
        switch e.type {
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged: b = 1
        case .otherMouseDown, .otherMouseUp, .otherMouseDragged: b = 2
        default: b = 0
        }

        switch e.type {
        case .mouseMoved:
            if inside { send(InputEvent(t: "move", x: x, y: y, flags: flags)) }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if inside {
                pressed.insert(b)
                send(InputEvent(t: "down", x: x, y: y, b: b, clicks: e.clickCount, flags: flags))
            }
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            if pressed.remove(b) != nil {
                send(InputEvent(t: "up", x: x, y: y, b: b, clicks: e.clickCount, flags: flags))
            }
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if pressed.contains(b) { send(InputEvent(t: "drag", x: x, y: y, b: b, flags: flags)) }
        case .scrollWheel:
            let k = e.hasPreciseScrollingDeltas ? 1.0 : 10.0
            if inside { send(InputEvent(t: "scroll", dx: e.scrollingDeltaX * k, dy: e.scrollingDeltaY * k, flags: flags)) }
        default: break
        }
        return e
    }
}
