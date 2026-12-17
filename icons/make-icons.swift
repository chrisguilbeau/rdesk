// Makes the icons from icons/source.png, which holds two pixel-art Macs side by side:
// a telescope (left) and a moon (right).
//   icons/Viewer.icns  the telescope: the Dock icon of each session, which looks at another Mac
//   icons/Server.icns  the moon: the Dock icon of the part that runs in the menu bar
//   icons/rdesk.icns   the moon again, for the app in Finder
//   swift icons/make-icons.swift      (run from the project folder)
import AppKit

let sheet = NSBitmapImageRep(data: try! Data(contentsOf: URL(fileURLWithPath: "icons/source.png")))!
let W = sheet.pixelsWide, H = sheet.pixelsHigh

/// The box around the visible pixels between columns x0 and x1 (top-left origin).
func bounds(_ x0: Int, _ x1: Int) -> (x: Int, y: Int, w: Int, h: Int) {
    var minX = x1, maxX = x0, minY = H, maxY = 0
    for y in 0..<H { for x in x0..<x1 where sheet.colorAt(x: x, y: y)!.alphaComponent > 0.5 {
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
    } }
    return (minX, minY, maxX - minX + 1, maxY - minY + 1)
}

func icon(_ file: String, half: Int) {
    let b = bounds(half * W / 2, (half + 1) * W / 2)
    let n = 1024
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // Fit it in the standard macOS icon area (824 of 1024), centered.
    let scale = 824.0 / Double(max(b.w, b.h))
    let w = Double(b.w) * scale, h = Double(b.h) * scale
    let crop = sheet.cgImage!.cropping(to: CGRect(x: b.x, y: b.y, width: b.w, height: b.h))!
    NSGraphicsContext.current!.cgContext.interpolationQuality = .high
    NSGraphicsContext.current!.cgContext.draw(crop, in: CGRect(x: (1024 - w) / 2, y: (1024 - h) / 2, width: w, height: h))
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
    try? FileManager.default.removeItem(atPath: "icons/\(file).png")
    try? FileManager.default.copyItem(atPath: big, toPath: "icons/\(file).png")
    try? FileManager.default.removeItem(atPath: set)
}

icon("Viewer", half: 0)
icon("Server", half: 1)
icon("rdesk", half: 1)
