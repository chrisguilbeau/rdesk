import AppKit
import Network

setvbuf(stdout, nil, _IOLBF, 0)

func usage() -> Never {
    print("""
        usage:
          rdesk key
              set this Mac's network key: Macs with the same key can connect to each other
              (asks for the words; RDESK_KEY=<words> also works for any command)
          rdesk server [port]
              share this Mac's screen (default port 5999), as "Share This Mac" in rdesk.app does
          rdesk login [on|off]
              show or set whether rdesk.app opens at login (run the rdesk inside the app)
          rdesk client <ip> [port] [--sound] [--window]
              view and control a Mac running the server, full screen at this screen's resolution;
              rdesk.app does the same with a window to pick the Mac.
              --sound    play the remote Mac's sound here and send this Mac's microphone;
                         without it, sound stays on the remote Mac
              --window   show the remote display as it is, in a window
              In full screen all keys, system shortcuts included, go to the remote Mac, except
              Ctrl-Option-Cmd-F (toggle full screen), -M (minimize) and -Q (disconnect)
          rdesk check
              time this Mac's video encoder and decoder, which decide sharp mode and 4:4:4 colour
        """)
    exit(1)
}

/// This Mac's network key, or the reason to stop.
func requireKey() -> Data {
    guard let key = NetworkKey.current else {
        print("no network key: run `rdesk key`, or choose Network Key in the rdesk menu")
        exit(1)
    }
    return key
}

let useMic = CommandLine.arguments.contains("--sound") || CommandLine.arguments.contains("--mic")
let windowed = CommandLine.arguments.contains("--window")
var args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
// Opened as an app (double-click, or macOS reopening it after a permission change):
// the menu bar part, which opens the viewer as a second process of the same program.
if args.isEmpty, let mode = Bundle.main.object(forInfoDictionaryKey: "RDMode") as? String {
    args = [mode]
    // Opened at login there is nowhere for the output to go: keep the log where a deploy puts it.
    var st = stat()
    if fstat(1, &st) == 0, st.st_mode & S_IFMT == S_IFCHR, isatty(1) == 0 {
        freopen("/tmp/rdesk.log", "a", stdout)
        dup2(1, 2)
    }
}

let app = NSApplication.shared

switch args.first {
case "app":
    let agent = Agent()
    app.delegate = agent
    signal(SIGTERM, SIG_IGN)
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    term.setEventHandler {
        agent.server.shutdown()
        exit(0)
    }
    term.resume()
    app.setActivationPolicy(.regular)   // in the Dock as well as the menu bar
    setDockIcon("Server")
    withExtendedLifetime((agent, term)) { app.run() }
case "server":
    let port = args.count > 1 ? UInt16(args[1]) ?? 5999 : 5999
    let server = Server()
    server.onFailure = { _ in exit(1) }
    do { try server.start(port: port, key: requireKey()) } catch {
        print("cannot start: \(error)")
        exit(1)
    }
    // Clean up when asked to stop (pkill, logout), not only when quit from the menu.
    signal(SIGTERM, SIG_IGN)
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    term.setEventHandler {
        server.shutdown()
        exit(0)
    }
    term.resume()
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(server) { app.run() }
case "viewer":
    let launcher = Launcher()
    app.delegate = launcher
    // The menu bar part asks for the window this way when the viewer is already open.
    signal(SIGUSR1, SIG_IGN)
    let shown = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    shown.setEventHandler { launcher.show() }
    shown.resume()
    app.setActivationPolicy(.accessory)   // in the Dock only while connected; see Launcher
    setDockIcon("Viewer")
    app.run()
case "client":
    guard args.count >= 2 else { usage() }
    let port = args.count > 2 ? UInt16(args[2]) ?? 5999 : 5999
    let client = Client(name: args[1], endpoint: .hostPort(host: NWEndpoint.Host(args[1]), port: NWEndpoint.Port(rawValue: port)!),
                        key: requireKey(), mic: useMic, fullScreen: !windowed,
                        maxWidth: fullResolution)
    client.onEnd = { _ in exit(0) }
    app.setActivationPolicy(.regular)
    DispatchQueue.main.async { client.start() }
    app.run()
case "key":
    // Asked for, not taken from the command line, where other programs could read it.
    let words: String
    if isatty(0) != 0 {
        guard let a = getpass("Network key: ").map({ String(cString: $0) }),
              let b = getpass("Again: ").map({ String(cString: $0) }), a == b else {
            print("the two did not match")
            exit(1)
        }
        words = a
    } else {
        words = readLine() ?? ""
    }
    guard let problem = keyProblem(words) else {
        let key = NetworkKey.derive(words)
        NetworkKey.save(key)
        print("network key set: network \(NetworkKey.fingerprint(key)); reopen rdesk.app if it is sharing")
        exit(0)
    }
    print(problem)
    exit(1)
case "login":
    guard LoginItem.available else {
        print("run the rdesk inside the app: rdesk.app/Contents/MacOS/rdesk login on")
        exit(1)
    }
    if args.count > 1 {
        guard ["on", "off"].contains(args[1]) else { usage() }
        if let problem = LoginItem.set(args[1] == "on") {
            print("open at login: \(problem)")
            exit(1)
        }
    }
    print("open at login: \(LoginItem.enabled ? "on" : "off")")
    exit(0)
case "check":
    print(VideoChecks.encoder.summary)
    print("decodes 4:4:4 in hardware: \(VideoChecks.decodes444 ? "yes" : "no")")
    exit(0)
case "probe":
    // Diagnostic: rdesk probe <ip> [seconds] [--tone] [--click]
    guard args.count >= 2 else { usage() }
    let probe = Probe(host: args[1], key: requireKey(), seconds: args.count > 2 ? Double(args[2]) ?? 15 : 15,
                      flags: Set(CommandLine.arguments.filter { $0.hasPrefix("--") }))
    probe.start()
    dispatchMain()
default:
    usage()
}
