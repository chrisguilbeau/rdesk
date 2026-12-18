import AppKit
import ServiceManagement

/// "Open at Login", as listed in System Settings > General > Login Items.
/// Only an app bundle can be a login item.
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

/// How a viewer tells the menu bar part what it shows: "<process id> <name of the Mac, or nothing>".
let viewerNote = Notification.Name("local.rdesk.viewer.session")

/// The menu bar part of rdesk.app: shares this Mac if asked to, and opens the viewer.
///
/// Each viewer is another process of the same program, one per Mac being viewed. It has to be: the server's virtual
/// microphone takes everything its own process plays off the speakers, so in one process the
/// sound of a Mac being viewed would end up there too.
final class Agent: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let server = Server()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let defaults = UserDefaults.standard
    private var viewers: [Process] = []
    private var sessions: [Int32: String] = [:]   // viewers that are connected, by process: the Mac's name
    private var problem: String?

    /// Off until switched on, except where the old server app was in use (it left a password).
    /// Without a network key it stays off in effect, and the menu says why.
    private var sharing: Bool {
        get { defaults.object(forKey: "share") as? Bool ?? (defaults.string(forKey: "password") != nil) }
        set { defaults.set(newValue, forKey: "share") }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        let main = NSMenu(), top = NSMenuItem(), appMenu = NSMenu()
        appMenu.addItem(withTitle: "Connect to a Mac…", action: #selector(openViewer), keyEquivalent: "n").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit rdesk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        top.submenu = appMenu
        main.addItem(top)
        NSApp.mainMenu = main
        server.onChange = { [weak self] in DispatchQueue.main.async { self?.refresh() } }
        server.onFailure = { [weak self] why in DispatchQueue.main.async { self?.problem = why; self?.refresh() } }
        DistributedNotificationCenter.default().addObserver(
            forName: viewerNote, object: nil, queue: .main) { [weak self] note in
            guard let parts = (note.object as? String)?.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false),
                  parts.count == 2, let pid = Int32(parts[0]) else { return }
            self?.sessions[pid] = parts[1].isEmpty ? nil : String(parts[1])
        }
        if sharing { startSharing() }
        refresh()

        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !atLogin, !CommandLine.arguments.contains("--background") { openViewer() }
    }

    /// Opening the app again (Finder, Spotlight) while it is in the menu bar.
    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openViewer()
        return false
    }

    /// Right-click on the Dock icon. macOS adds Quit itself.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Connect to a Mac…", action: #selector(openViewer), keyEquivalent: "").target = self
        addSessions(to: menu)
        return menu
    }

    private func addSessions(to menu: NSMenu) {
        for v in viewers where v.isRunning {
            guard let name = sessions[v.processIdentifier] else { continue }
            let mi = NSMenuItem(title: "Show \(name)", action: #selector(showSession(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = v
            menu.addItem(mi)
        }
    }

    /// However rdesk is quit: its menus, the Dock, or logging out.
    func applicationWillTerminate(_ note: Notification) {
        for v in viewers where v.isRunning { v.terminate() }
        server.shutdown()
    }

    private func startSharing() {
        problem = nil
        guard let key = NetworkKey.current else {
            problem = "no network key yet"
            return
        }
        do { try server.start(port: 5999, key: key) } catch { problem = "\(error)" }
    }

    /// Asks for the network key. Returns false if cancelled.
    @discardableResult @objc private func setKey() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Network Key"
        alert.informativeText = "Type the same words on each of your Macs. Any Mac with them can connect to any other that shares its screen. rdesk keeps only a key made from the words, in a file only you can read."
        let words = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 280, height: 24))
        words.placeholderString = "a few words, 12 characters or more"
        let again = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        again.placeholderString = "the same again"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 54))
        box.addSubview(words)
        box.addSubview(again)
        alert.accessoryView = box
        alert.addButton(withTitle: "Set Key")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = words
        NSApp.activate(ignoringOtherApps: true)
        while true {
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            if let problem = keyProblem(words.stringValue) {
                alert.informativeText = problem
            } else if words.stringValue != again.stringValue {
                alert.informativeText = "The two did not match. Type them again."
                again.stringValue = ""
            } else {
                break
            }
        }
        let key = NetworkKey.derive(words.stringValue)   // well under a second on Apple silicon, a few on Intel
        NetworkKey.save(key)
        print("network key set: network \(NetworkKey.fingerprint(key))")
        if sharing {
            server.stop()
            startSharing()
        }
        refresh()
        return true
    }

    @objc private func openViewer() {
        viewers.removeAll { !$0.isRunning }
        // One that is not connected is still showing its list of Macs: use that.
        if let idle = viewers.first(where: { sessions[$0.processIdentifier] == nil }) {
            kill(idle.processIdentifier, SIGUSR1)
            return
        }
        let p = Process()
        p.executableURL = Bundle.main.executableURL
        p.arguments = ["viewer"]
        do { try p.run(); viewers.append(p) } catch { print("cannot open the viewer: \(error)") }
    }

    // MARK: Menu

    private var permitted: Bool { CGPreflightScreenCaptureAccess() && AXIsProcessTrusted() }

    private func refresh() {
        let name = !sharing ? "eye" : problem != nil || !permitted ? "display.trianglebadge.exclamationmark"
            : server.client != nil ? "play.display" : "display"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "rdesk")
            ?? NSImage(systemSymbolName: "display", accessibilityDescription: "rdesk")
        item.button?.image = image
        item.button?.title = image == nil ? "rdesk" : ""
        item.button?.toolTip = "rdesk"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector? = nil, _ object: Any? = nil, on: Bool = false) {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
            mi.target = self
            mi.representedObject = object
            mi.state = on ? .on : .off
            menu.addItem(mi)
        }
        add("Connect to a Mac…", #selector(openViewer))
        addSessions(to: menu)
        menu.addItem(.separator())
        add("Share This Mac", #selector(toggleSharing), on: sharing)
        if sharing {
            if let problem {
                add("Cannot share: \(problem)")
            } else {
                add(server.client.map { "Connected: \($0)" } ?? "Nobody is connected")
            }
            if !CGPreflightScreenCaptureAccess() {
                add("Screen Recording needed: open Settings, then reopen rdesk", #selector(openSettings(_:)), "Privacy_ScreenCapture")
            }
            if !AXIsProcessTrusted() {
                add("Accessibility needed: open Settings, then reopen rdesk", #selector(openSettings(_:)), "Privacy_Accessibility")
            }
            for ip in localIPs() { add("Address: \(ip)", #selector(copy(_:)), ip) }
        }
        menu.addItem(.separator())
        if let key = NetworkKey.current {
            add("Network Key: \(NetworkKey.fingerprint(key))  (Change…)", #selector(setKey))
        } else {
            add("Set Network Key…", #selector(setKey))
        }
        if LoginItem.available { add("Open at Login", #selector(toggleLogin), on: LoginItem.enabled) }
        add("Quit rdesk", #selector(quit))
    }

    @objc private func showSession(_ sender: NSMenuItem) {
        guard let v = sender.representedObject as? Process, v.isRunning else { return }
        kill(v.processIdentifier, SIGUSR1)
    }

    @objc private func toggleSharing() {
        if !sharing, NetworkKey.current == nil, !setKey() { return }
        sharing.toggle()
        if sharing { startSharing() } else { server.stop() }
        refresh()
    }

    @objc private func openSettings(_ sender: NSMenuItem) {
        guard let pane = sender.representedObject as? String,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func copy(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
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
        NSApp.terminate(nil)
    }
}
