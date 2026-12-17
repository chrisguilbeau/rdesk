import AppKit
import Network
import SystemConfiguration

/// The viewer app's window: pick a Mac found on the network (or type an address), connect.
final class Launcher: NSObject, NSApplicationDelegate, NSComboBoxDelegate {
    private var window: NSWindow!
    private let address = NSComboBox()
    private let keyField = NSSecureTextField()
    private let full = NSButton(checkboxWithTitle: "Full screen, at this screen's resolution", target: nil, action: nil)
    private let mic = NSButton(checkboxWithTitle: "Use this Mac's speakers and microphone", target: nil, action: nil)
    private let quality = NSPopUpButton()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let connect = NSButton(title: "Connect", target: nil, action: nil)
    private var browser: NWBrowser?
    /// What the list offers: one entry per Mac and network link it can be reached over.
    private var found: [String: (endpoint: NWEndpoint, interface: NWInterface?)] = [:]
    /// The two sources of that list: Bonjour on this network, and Macs on the tailnet.
    private var nearby: [String: (endpoint: NWEndpoint, interface: NWInterface?)] = [:]
    private var tailnet: [String: (endpoint: NWEndpoint, interface: NWInterface?)] = [:]
    private var tailnetTimer: Timer?
    private var session: Client?
    /// Addresses typed by hand that connected: Macs on other networks, which browsing cannot find.
    private var typed: [String] { UserDefaults.standard.stringArray(forKey: "typed") ?? [] }
    private let defaults = UserDefaults.standard

    /// Brings the viewer forward: the session if there is one, otherwise the window to pick a Mac.
    func show() {
        NSApp.activate(ignoringOtherApps: true)
        if let session { session.show() } else { window.makeKeyAndOrderFront(nil) }
    }

    private func tellAgent(_ name: String) {
        DistributedNotificationCenter.default().postNotificationName(
            viewerNote, object: "\(getpid()) \(name)", userInfo: nil, deliverImmediately: true)
    }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        show()
        return false
    }

    /// Settings from when the viewer was an app of its own.
    private func importOldSettings() {
        guard defaults.object(forKey: "address") == nil, let old = UserDefaults(suiteName: "local.rdesk.viewer") else { return }
        for key in ["address", "typed", "fullScreen", "mic", "sharp"] {
            if let v = old.object(forKey: key) { defaults.set(v, forKey: key) }
        }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        importOldSettings()
        defaults.register(defaults: ["fullScreen": true, "mic": false, "sharp": true])
        buildMenu()
        buildWindow()
        browse()
        browseTailnet()
        tailnetTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.browseTailnet() }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    // Without an Edit menu, Cmd-V would not paste into the key field.
    private func buildMenu() {
        let main = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit rdesk Viewer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        for menu in [appMenu, edit] {
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        NSApp.mainMenu = main
    }

    private func buildWindow() {
        address.placeholderString = "a Mac on this network, or an IP address"
        address.delegate = self
        address.completes = true
        address.stringValue = defaults.string(forKey: "address") ?? ""
        address.addItems(withObjectValues: typed)
        showKey()
        full.state = defaults.bool(forKey: "fullScreen") ? .on : .off
        mic.state = defaults.bool(forKey: "mic") ? .on : .off
        quality.addItems(withTitles: ["Sharpest: full resolution, about 30 frames a second",
                                      "Smoother: slightly soft, about 50 frames a second"])
        quality.selectItem(at: defaults.bool(forKey: "sharp") ? 0 : 1)
        status.textColor = .secondaryLabelColor
        status.stringValue = "In full screen every key goes to the remote Mac, except\nCtrl-Option-Cmd-F (leave full screen), -M (minimize), -Q (disconnect)."
        connect.target = self
        connect.action = #selector(connectNow)
        connect.keyEquivalent = "\r"

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Mac:"), address],
            [NSTextField(labelWithString: "Network key:"), keyField],
            [NSTextField(labelWithString: "Picture:"), quality],
            [NSGridCell.emptyContentView, full],
            [NSGridCell.emptyContentView, mic],
            [NSGridCell.emptyContentView, status],
            [NSGridCell.emptyContentView, connect],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10
        grid.cell(for: connect)?.xPlacement = .trailing
        grid.translatesAutoresizingMaskIntoConstraints = false
        address.widthAnchor.constraint(equalToConstant: 300).isActive = true

        let content = NSView()
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
        ])
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Connect to a Mac"
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(NetworkKey.current == nil ? keyField : address)
    }

    /// Lists the Macs running the rdesk server on this network.
    private func browse() {
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: bonjourType, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            nearby = [:]
            let links = linkNames()
            let ours = NetworkKey.current.map(NetworkKey.fingerprint)
            for r in results {
                guard case .service(let name, _, _, _) = r.endpoint, name != Host.current().localizedName else { continue }
                // Only Macs in this network (all of them while there is no key yet).
                if let ours, case .bonjour(let txt) = r.metadata, txt["net"] != ours { continue }
                let usable = r.interfaces.filter { $0.type != .loopback && links[$0.name] != nil }
                if usable.isEmpty { nearby[name] = (r.endpoint, nil) }
                for i in usable { nearby["\(name) (\(links[i.name]!))"] = (r.endpoint, i) }
            }
            relist()
        }
        b.start(queue: .main)
        browser = b
    }

    /// Puts what both sources found, and the addresses typed before, in the list.
    private func relist() {
        found = nearby.merging(tailnet) { a, _ in a }
        let names = found.keys.sorted() + typed.filter { self.found[$0] == nil }
        // An address saved before links were listed ("cg-m1") becomes one of its entries.
        if found[address.stringValue] == nil, let match = entry(for: address.stringValue) {
            address.stringValue = match
        }
        address.removeAllItems()
        address.addItems(withObjectValues: names)
        if address.stringValue.isEmpty, let first = names.first { address.stringValue = first }
    }

    /// Bonjour stops at the edge of the local network, so Macs elsewhere are found through
    /// Tailscale: ask it for the Macs that are online and see which ones answer on the rdesk port.
    /// The knock is a bare TCP connection, which the server drops without disturbing a session.
    private func browseTailnet() {
        DispatchQueue.global().async { [weak self] in
            let tools = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
            guard let tool = tools.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = ["status", "--json"]
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let peers = top["Peer"] as? [String: [String: Any]] else { return }
            var answered: [String: (endpoint: NWEndpoint, interface: NWInterface?)] = [:]
            let lock = NSLock(), group = DispatchGroup()
            for peer in peers.values {
                guard peer["Online"] as? Bool == true, peer["OS"] as? String == "macOS",
                      let ip = (peer["TailscaleIPs"] as? [String])?.first,
                      let name = (peer["DNSName"] as? String)?.split(separator: ".").first else { continue }
                let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(ip), port: 5999)
                let knock = NWConnection(to: endpoint, using: .tcp)
                var done = false
                let finish: (Bool) -> Void = { up in
                    lock.lock()
                    let first = !done
                    done = true
                    if first, up { answered["\(name) (Tailscale)"] = (endpoint, nil) }
                    lock.unlock()
                    if first { knock.cancel(); group.leave() }
                }
                group.enter()
                knock.stateUpdateHandler = { state in
                    switch state {
                    case .ready: finish(true)
                    case .failed, .waiting: finish(false)
                    default: break
                    }
                }
                knock.start(queue: .global())
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) { finish(false) }
            }
            group.wait()
            DispatchQueue.main.async {
                guard let self, Set(answered.keys) != Set(self.tailnet.keys) else { return }
                self.tailnet = answered
                print("on the tailnet: \(answered.keys.sorted().joined(separator: ", "))")
                self.relist()
            }
        }
    }

    /// "cg-m1 (Thunderbolt)" -> "cg-m1": the Mac an entry stands for.
    private func mac(_ entry: String) -> String {
        guard entry.hasSuffix(")"), let r = entry.range(of: " (", options: .backwards) else { return entry }
        return String(entry[..<r.lowerBound])
    }

    /// The entry to use for a Mac named without a link: the wired one if there is a choice.
    private func entry(for name: String) -> String? {
        let all = found.keys.filter { mac($0) == name }.sorted()
        return all.first { !$0.hasSuffix("(Wi-Fi)") } ?? all.first
    }

    /// Network links by BSD name, as short labels: en0 -> "Wi-Fi", bridge0 -> "Thunderbolt".
    private func linkNames() -> [String: String] {
        var names: [String: String] = [:]
        for i in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
            guard let bsd = SCNetworkInterfaceGetBSDName(i) as String?,
                  let label = SCNetworkInterfaceGetLocalizedDisplayName(i) as String? else { continue }
            names[bsd] = label.replacingOccurrences(of: " Bridge", with: "")
        }
        return names
    }

    private func showKey() {
        keyField.stringValue = ""
        keyField.placeholderString = NetworkKey.current.map { "network \(NetworkKey.fingerprint($0)); type to change it" }
            ?? "the same words on each of your Macs"
    }

    @objc private func connectNow() {
        guard session == nil else { return }
        let name = address.stringValue.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            status.stringValue = "Choose a Mac or type its address."
            return
        }
        // New words: make the key from them first (slow on purpose), then connect with it.
        let words = keyField.stringValue
        if !words.isEmpty {
            if let problem = keyProblem(words) {
                status.stringValue = problem
                return
            }
            status.stringValue = "Making the key…"
            connect.isEnabled = false
            DispatchQueue.global().async {
                let key = NetworkKey.derive(words)
                DispatchQueue.main.async { [self] in
                    NetworkKey.save(key)
                    showKey()
                    connect.isEnabled = true
                    browser?.cancel()   // list again, for the Macs in this network
                    browse()
                    connectNow()
                }
            }
            return
        }
        guard let key = NetworkKey.current else {
            status.stringValue = "Type your network key: the same words on each of your Macs."
            window.makeFirstResponder(keyField)
            return
        }
        let endpoint: NWEndpoint
        var interface: NWInterface?
        if let e = found[name] {
            (endpoint, interface) = e
        } else {   // typed: host or host:port
            let parts = name.split(separator: ":")
            let port = parts.count == 2 ? UInt16(parts[1]) ?? 5999 : 5999
            guard let host = parts.first, let p = NWEndpoint.Port(rawValue: port) else { return }
            endpoint = .hostPort(host: NWEndpoint.Host(String(host)), port: p)
        }
        defaults.set(name, forKey: "address")
        defaults.set(full.state == .on, forKey: "fullScreen")
        defaults.set(mic.state == .on, forKey: "mic")
        let sharp = quality.indexOfSelectedItem == 0
        defaults.set(sharp, forKey: "sharp")

        status.stringValue = "Connecting to \(name)…"
        connect.isEnabled = false
        let c = Client(name: name, endpoint: endpoint, key: key, mic: mic.state == .on, fullScreen: full.state == .on,
                       maxWidth: sharp ? 8192 : 3840)
        c.interface = interface
        c.onConnected = { [weak self] in
            if let self, found[name] == nil, !typed.contains(name) { defaults.set(typed + [name], forKey: "typed") }
            self?.window.orderOut(nil)
            self?.tellAgent(name)
            // A session is in the Dock and Cmd-Tab; the window to pick a Mac belongs to rdesk's own icon.
            NSApp.setActivationPolicy(.regular)
            setDockIcon("Viewer", label: name.components(separatedBy: " (").first)
        }
        c.onEnd = { [weak self] reason in
            guard let self else { return }
            session = nil
            tellAgent("")
            NSApp.setActivationPolicy(.accessory)
            connect.isEnabled = true
            status.stringValue = reason == "disconnected" || reason == "closed" ? "Disconnected." : "Disconnected: \(reason)."
            // Leaving the Dock can hide the app's windows, so come forward once that is done.
            DispatchQueue.main.async { self.show() }
        }
        session = c
        c.start()
    }
}
