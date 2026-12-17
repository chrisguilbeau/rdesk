// Draws the icons: icons/rdesk.icns for the app (a hand serving an eye), and the Dock icons
// it switches to while running: icons/Server.icns (the hand and tray) and icons/Viewer.icns (the eye).
//   swift icons/make-icons.swift      (run from the project folder)
import AppKit

// A loud chartreuse tile with a black R filling it; on top, in magenta with a white edge, the badge.
let lime = NSColor(red: 0.78, green: 1.0, blue: 0.0, alpha: 1)
let magenta = NSColor(red: 1.0, green: 0.0, blue: 0.55, alpha: 1)

/// A 1024 x 1024 layer holding whatever `draw` paints, recolored to one flat color.
func layer(_ color: NSColor, _ draw: @escaping () -> Void) -> NSImage {
    NSImage(size: NSSize(width: 1024, height: 1024), flipped: false) { rect in
        draw()
        color.set()
        rect.fill(using: .sourceIn)
        return true
    }
}

/// A hand serving an eye on a tray: it shares this Mac and looks at others.
func badge() {
    // The eye...
    let cfg = NSImage.SymbolConfiguration(pointSize: 250, weight: .bold)
    if let symbol = NSImage(systemSymbolName: "eye.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
        let s = symbol.size
        symbol.draw(in: NSRect(x: 512 - s.width / 2, y: 660 - s.height / 2, width: s.width, height: s.height))
    }
    NSColor.black.setFill()
    // ...the tray...
    NSBezierPath(roundedRect: NSRect(x: 232, y: 436, width: 560, height: 50), xRadius: 25, yRadius: 25).fill()
    // ...and under it the hand: palm, thumb, and the arm coming up from the corner.
    NSBezierPath(roundedRect: NSRect(x: 400, y: 330, width: 230, height: 92), xRadius: 40, yRadius: 40).fill()
    NSBezierPath(roundedRect: NSRect(x: 352, y: 372, width: 110, height: 50), xRadius: 25, yRadius: 25).fill()
    let arm = NSBezierPath()
    arm.move(to: NSPoint(x: 470, y: 350)); arm.line(to: NSPoint(x: 620, y: 380))
    arm.line(to: NSPoint(x: 800, y: 230)); arm.line(to: NSPoint(x: 700, y: 150))
    arm.close()
    arm.fill()
}

func eye() {
    let cfg = NSImage.SymbolConfiguration(pointSize: 330, weight: .bold)
    guard let symbol = NSImage(systemSymbolName: "eye.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return }
    let s = symbol.size
    symbol.draw(in: NSRect(x: 512 - s.width / 2, y: 440 - s.height / 2, width: s.width, height: s.height))
}

func serve() {
    NSColor.black.setFill()
    // The cover and its knob...
    let dome = NSBezierPath()
    dome.move(to: NSPoint(x: 322, y: 500))
    dome.appendArc(withCenter: NSPoint(x: 512, y: 500), radius: 190, startAngle: 180, endAngle: 0, clockwise: true)
    dome.close()
    dome.fill()
    NSBezierPath(ovalIn: NSRect(x: 478, y: 680, width: 68, height: 68)).fill()
    // ...the tray...
    NSBezierPath(roundedRect: NSRect(x: 232, y: 436, width: 560, height: 50), xRadius: 25, yRadius: 25).fill()
    // ...and under it the hand: palm, thumb, and the arm coming up from the corner.
    NSBezierPath(roundedRect: NSRect(x: 400, y: 330, width: 230, height: 92), xRadius: 40, yRadius: 40).fill()
    NSBezierPath(roundedRect: NSRect(x: 352, y: 372, width: 110, height: 50), xRadius: 25, yRadius: 25).fill()
    let arm = NSBezierPath()
    arm.move(to: NSPoint(x: 470, y: 350)); arm.line(to: NSPoint(x: 620, y: 380))
    arm.line(to: NSPoint(x: 800, y: 230)); arm.line(to: NSPoint(x: 700, y: 150))
    arm.close()
    arm.fill()
}

func icon(_ file: String, badge: @escaping () -> Void) {
    let n = 1024.0
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(n), pixelsHigh: Int(n), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // Background tile, on the standard macOS icon grid.
    let frame = NSRect(x: 100, y: 100, width: 824, height: 824)
    let tile = NSBezierPath(roundedRect: frame, xRadius: 185, yRadius: 185)
    lime.setFill()
    tile.fill()

    // The R, stretched to fill the tile.
    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 800, nil)
    var ch: [UniChar] = [0x52], glyph: [CGGlyph] = [0]
    CTFontGetGlyphsForCharacters(font, &ch, &glyph, 1)
    if let r = CTFontCreatePathForGlyph(font, glyph[0], nil) {
        let box = r.boundingBoxOfPath, inside = frame.insetBy(dx: 70, dy: 70)
        var t = CGAffineTransform(translationX: inside.minX, y: inside.minY)
            .scaledBy(x: inside.width / box.width, y: inside.height / box.height)
            .translatedBy(x: -box.minX, y: -box.minY)
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.addPath(r.copy(using: &t)!)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fillPath()
    }

    // The badge: white all around it first, so it reads over the R and over the tile alike.
    let full = NSRect(x: 0, y: 0, width: n, height: n)
    let edge = layer(.white, badge)
    for i in 0..<24 {
        let a = Double(i) / 24 * 2 * .pi
        edge.draw(in: full.offsetBy(dx: 22 * cos(a), dy: 22 * sin(a)))
    }
    layer(magenta, badge).draw(in: full)
    NSGraphicsContext.current = nil

    let set = "icons/\(file).iconset"
    try? FileManager.default.removeItem(atPath: set)
    try! FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
    let big = "\(set)/icon_512x512@2x.png"
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: big))
    func run(_ tool: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        try! p.run(); p.waitUntilExit()
    }
    for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                       ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512)] {
        run("/usr/bin/sips", ["-z", "\(px)", "\(px)", big, "--out", "\(set)/icon_\(name).png"])
    }
    run("/usr/bin/iconutil", ["-c", "icns", set, "-o", "icons/\(file).icns"])
    try? FileManager.default.copyItem(atPath: big, toPath: "icons/\(file).png")
    try? FileManager.default.removeItem(atPath: set)
}

for f in ["rdesk", "Server", "Viewer"] { try? FileManager.default.removeItem(atPath: "icons/\(f).png") }
icon("rdesk", badge: badge)
icon("Server", badge: serve)
icon("Viewer", badge: eye)
