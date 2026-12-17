import AppKit

/// Puts one of the bundled icons in the Dock: "Server" for the menu bar part, "Viewer" for a
/// session. With a label (the Mac a session shows), the name is written across the bottom,
/// so several sessions can be told apart in the Dock.
func setDockIcon(_ file: String, label: String? = nil) {
    guard let url = Bundle.main.url(forResource: file, withExtension: "icns"),
          let base = NSImage(contentsOf: url) else { return }
    guard let label, !label.isEmpty else {
        NSApp.applicationIconImage = base
        return
    }
    NSApp.applicationIconImage = NSImage(size: NSSize(width: 512, height: 512), flipped: false) { rect in
        base.draw(in: rect)
        let font = NSFont.systemFont(ofSize: 90, weight: .heavy)
        var text = NSAttributedString(string: label, attributes: [.font: font, .foregroundColor: NSColor.white])
        // Shrink a long name to fit the tile.
        let room = rect.width * 0.84
        if text.size().width > room {
            let smaller = NSFont.systemFont(ofSize: max(40, 90 * room / text.size().width), weight: .heavy)
            text = NSAttributedString(string: label, attributes: [.font: smaller, .foregroundColor: NSColor.white])
        }
        let s = text.size()
        let w = min(s.width, room)
        let box = NSRect(x: rect.midX - w / 2 - 20, y: 30, width: w + 40, height: s.height + 12)
        NSColor.black.setFill()
        NSBezierPath(roundedRect: box, xRadius: 24, yRadius: 24).fill()
        NSBezierPath(rect: box.insetBy(dx: 12, dy: 0)).setClip()
        text.draw(at: NSPoint(x: rect.midX - s.width / 2, y: box.minY + 6))
        return true
    }
}
