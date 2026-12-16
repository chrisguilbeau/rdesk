import AppKit
import ServiceManagement

/// "Open at Login" for the server app, as listed in System Settings > General > Login Items.
/// Only an app bundle can be a login item, so this is nil when run as a bare command.
enum LoginItem {
    static var available: Bool { Bundle.main.bundleURL.pathExtension == "app" }
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }
    /// Returns nil when done, or what went wrong.
    static func set(_ on: Bool) -> String? {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// Menu bar icon for the server: shows whether it is running, connected and permitted.
final class ServerMenu: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let server: Server

    init(server: Server) {
        self.server = server
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        server.onChange = { [weak self] in DispatchQueue.main.async { self?.refresh() } }
        refresh()
    }

    private var permitted: Bool { CGPreflightScreenCaptureAccess() && AXIsProcessTrusted() }

    private func refresh() {
        let name = !permitted ? "display.trianglebadge.exclamationmark" : server.client != nil ? "play.display" : "display"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "rdesk")
            ?? NSImage(systemSymbolName: "display", accessibilityDescription: "rdesk")
        item.button?.image = image
        item.button?.title = image == nil ? "rdesk" : ""
        item.button?.toolTip = "rdesk server"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector? = nil, _ object: Any? = nil) {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
            mi.target = self
            mi.representedObject = object
            menu.addItem(mi)
        }
        add(server.client.map { "rdesk: connected to \($0)" } ?? "rdesk: waiting for a client on port \(server.port)")
        menu.addItem(.separator())
        if CGPreflightScreenCaptureAccess() {
            add("Screen Recording: allowed")
        } else {
            add("Screen Recording: needed — open Settings, then restart rdesk", #selector(openSettings(_:)), "Privacy_ScreenCapture")
        }
        if AXIsProcessTrusted() {
            add("Accessibility: allowed")
        } else {
            add("Accessibility: needed — open Settings, then restart rdesk", #selector(openSettings(_:)), "Privacy_Accessibility")
        }
        menu.addItem(.separator())
        add("Copy the command to connect:")
        for ip in localIPs() {
            let cmd = "rdesk client \(ip) \(server.password)" + (server.port == 5999 ? "" : " \(server.port)")
            add("  " + cmd, #selector(copy(_:)), cmd)
        }
        menu.addItem(.separator())
        if LoginItem.available {
            add("Open at Login", #selector(toggleLogin))
            menu.items.last?.state = LoginItem.enabled ? .on : .off
        }
        add("Quit rdesk", #selector(quit))
    }

    @objc private func openSettings(_ sender: NSMenuItem) {
        guard let pane = sender.representedObject as? String,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func copy(_ sender: NSMenuItem) {
        guard let cmd = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
    }

    @objc private func toggleLogin() {
        if let problem = LoginItem.set(!LoginItem.enabled) {
            print("open at login: \(problem)")
            let alert = NSAlert()
            alert.messageText = "Could not change Open at Login"
            alert.informativeText = problem
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    @objc private func quit() {
        server.shutdown()
        NSApp.terminate(nil)
    }
}
