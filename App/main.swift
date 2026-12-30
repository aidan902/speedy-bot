import AppKit
import Carbon.HIToolbox
import Vision
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let state = AppState()
    private var statusItem: StatusItemController?
    private var window: MainWindowController?
    private var setup: SetupWindowController?
    private var onePasswordSetup: OnePasswordSetupWindowController?
    private var observers: [DarwinObserver] = []
    private var isSecondCopy = false
    /// speedybot:// links that arrived before the app had finished starting (a link that launched it).
    private var pendingLinks: [URL] = []
    private var launchedByLink = false
    private var started = false

    /// The link handler has to be in place before launching finishes, or the link that started the app is lost.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleGetURL(_:withReply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    /// speedybot://toggle and friends, from a Logitech keypad key, Shortcuts or a script.
    @objc func handleGetURL(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: text) else { return }
        if started {
            state.handle(url: url)
        } else {
            launchedByLink = true
            pendingLinks.append(url)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Opened straight from the disk image or the Downloads folder: macOS runs such a copy from a temporary,
        // read-only place, where the permission, the login item and updates do not stick.
        let path = Bundle.main.bundlePath
        if path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/") {
            isSecondCopy = true
            let alert = NSAlert()
            alert.messageText = "Move Speedy Bot to Applications first"
            alert.informativeText = "Drag Speedy Bot into the Applications folder, then open it from there."
            alert.addButton(withTitle: "Quit")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        // One copy only. Opening the same app again just brings up its window. A copy from a DIFFERENT place
        // (a freshly downloaded update) takes over from the running one, so the tech gets what they opened.
        let me = NSRunningApplication.current
        let twins = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != me.processIdentifier && $0.activationPolicy != .prohibited }   // not a diagnostic run
        for twin in twins {
            let samePlace = twin.bundleURL?.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
            // Two copies started at the same moment: the later one takes over, the earlier one carries on (the
            // process number breaks a tie, so exactly one of the two acts).
            let twinLaunch = twin.launchDate ?? .distantPast, myLaunch = me.launchDate ?? Date()
            let twinIsNewer = twinLaunch > myLaunch || (twinLaunch == myLaunch && twin.processIdentifier > me.processIdentifier)
            if samePlace {
                // Opened again from the same place: the copy already running shows its window, and this one goes.
                // When both started together, only the newer one goes (each would otherwise quit for the other).
                if twinIsNewer { continue }
                isSecondCopy = true
                SpeedyShared.post(SpeedyShared.showWindowNotification)
                NSApp.terminate(nil)
                return
            }
            if twinIsNewer { continue }
            twin.terminate()   // a normal quit: it puts the screenshot settings back on its way out
            let deadline = Date().addingTimeInterval(5)
            while !twin.isTerminated, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            if !twin.isTerminated { twin.forceTerminate() }
        }

        // Started by the login item: no window, just the Dock and menu bar icons. Opened by the tech: show the window.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let launchedAtLogin = event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        // Started by a link (a keypad key, a script): stay in the background like a login launch.
        launchedByLink = launchedByLink || (event?.eventClass == AEEventClass(kInternetEventClass) && event?.eventID == AEEventID(kAEGetURL))

        MainMenu.install(target: self)
        let window = MainWindowController(state: state)
        self.window = window
        state.showWindow = { [weak window] in window?.show() }
        state.showSetup = { [weak self] in self?.showSetup(askImmediately: false) }
        state.showOnePasswordSetup = { [weak self] in self?.setUpOnePassword(nil) }
        statusItem = StatusItemController(state: state)
        observers = [
            DarwinObserver(name: SpeedyShared.changedNotification) { [weak self] in self?.state.reloadFromStore() },
            DarwinObserver(name: SpeedyShared.showWindowNotification) { [weak self] in self?.window?.show() },
        ]
        // The keypad's action keys act only with a fresh press file from the plugin (see KeypadPress).
        let keys: [(String, AppState.KeyAction)] = [(SpeedyShared.keyTypeNotification, .type), (SpeedyShared.keyCaptureNotification, .capture),
                                                     (SpeedyShared.keyPasteNotification, .paste), (SpeedyShared.keyPasteSendNotification, .pasteSend),
                                                     (SpeedyShared.keyAutoSendNotification, .autoSend), (SpeedyShared.keyAutoMCPNotification, .autoMCP),
                                                     (SpeedyShared.keyTicketNotification, .ticket),
                                                     (SpeedyShared.keyTicket1Notification, .ticket1), (SpeedyShared.keyTicket2Notification, .ticket2),
                                                     (SpeedyShared.keyTicket3Notification, .ticket3), (SpeedyShared.keyTicketNewNotification, .ticketNew),
                                                     (SpeedyShared.keyPasswordNotification, .password)]
        for (name, action) in keys {
            observers.append(DarwinObserver(name: name) { [weak self] in
                let key = action.rawValue.lowercased()
                guard KeypadPress.consume(key) else {
                    SpeedyShared.log.notice("keypad: \(key, privacy: .public) signal ignored (no fresh press from the keypad plugin)")
                    return
                }
                self?.state.keyAction(action)
            })
        }
        state.start()
        started = true
        for link in pendingLinks { state.handle(url: link) }
        pendingLinks = []
        SpeedyShared.log.notice("launched; accessibility=\(Permissions.accessibilityTrusted) atLogin=\(launchedAtLogin) byLink=\(self.launchedByLink) pasteboardAccess=\(Permissions.pasteboardAccess, privacy: .public)")
        // The Control Center control starts the app in the background; that should not throw a window up either.
        let quietStamp = SpeedyShared.defaults.double(forKey: SpeedyShared.quietLaunchKey)
        let launchedByControl = abs(Date().timeIntervalSince1970 - quietStamp) < 15
        SpeedyShared.defaults.removeObject(forKey: SpeedyShared.quietLaunchKey)
        if !SpeedyShared.bool(SpeedyShared.setupDoneKey, default: false) {
            showSetup(askImmediately: true)   // first run: which chat app, and every permission, right away
        } else if !(launchedAtLogin || launchedByControl || launchedByLink) || !Permissions.accessibilityTrusted {
            window.show()
        }
    }

    func showSetup(askImmediately: Bool) {
        if setup == nil {
            setup = SetupWindowController(state: state) { [weak self] in
                SpeedyShared.defaults.set(true, forKey: SpeedyShared.setupDoneKey)
                self?.setup?.close()
                self?.window?.show()
            }
        }
        setup?.show(askImmediately: askImmediately)
    }

    @objc func setUpPermissions(_ sender: Any?) { showSetup(askImmediately: false) }

    @objc func setUpOnePassword(_ sender: Any?) {
        let controller = onePasswordSetup ?? OnePasswordSetupWindowController(state: state)
        onePasswordSetup = controller
        controller.show()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Back from 1Password or the installer to the steps, not to the main window over them.
        if let steps = onePasswordSetup, steps.isOpen { steps.show(); return false }
        window?.show()
        return true
    }

    /// Closing the window leaves Speedy Bot working; Quit is what stops it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @objc func showMainWindow(_ sender: Any?) { state.page = .switches; window?.show() }

    @objc func showMultiPing(_ sender: Any?) { state.page = .multiPing; window?.show() }

    @objc func checkForUpdates(_ sender: Any?) {
        window?.show()   // the result appears at the bottom of the window
        state.updater.check(userAsked: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if !isSecondCopy { state.shutdown() }
    }
}

/// A diagnostic run of this binary (--check-chat, --dump-chat, …): AppKit is needed, but this process must not count
/// as a running Speedy Bot. Background-only, so an app starting at the same moment does not take it for a copy that is
/// already running and quit in its favour.
func diagnosticRun() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
}

// `--selftest`: prove the signed binary starts and its pieces load, without showing anything.
if CommandLine.arguments.contains("--selftest") {
    let map = LayoutKeyMap.current()
    print("speedybot selftest: layout=\(map?.layoutName ?? "none") keys=\(map?.map.count ?? 0) group=\(SpeedyShared.groupID)")
    // The arithmetic behind Multi Ping, checked on every build.
    var failures: [String] = []
    func expect(_ name: String, _ got: String, _ want: String) { if got != want { failures.append("\(name): got \(got), want \(want)") } }
    let base = IPv4("10.1.37.46")!
    expect("mask /23", IPv4.mask(prefix: 23).description, "255.255.254.0")
    expect("prefix of mask", String(IPv4.prefix(ofMask: "255.255.254.0") ?? -1), "23")
    expect("bad mask", String(IPv4.prefix(ofMask: "255.0.255.0") ?? -1), "-1")
    expect("network /23", base.network(prefix: 23).description, "10.1.36.0")
    expect("broadcast /23", base.broadcast(prefix: 23).description, "10.1.37.255")
    let ips = { (text: String, prefix: Int) in TargetParser.parse(text, base: base, prefix: prefix).targets.map { $0.ip?.description ?? "bad(\($0.input))" }.joined(separator: " ") }
    expect("last octet", ips(".1", 24), "10.1.37.1")
    expect("several", ips(".3 .5 .9", 24), "10.1.37.3 10.1.37.5 10.1.37.9")
    expect("two octets", ips(".36.200, 37.1", 23), "10.1.36.200 10.1.37.1")
    expect("full address", ips("10.0.0.1", 24), "10.0.0.1")
    expect("range", ips(".10-.12", 24), "10.1.37.10 10.1.37.11 10.1.37.12")
    expect("range plain", ips("10-12", 24), "10.1.37.10 10.1.37.11 10.1.37.12")
    expect("duplicates", ips(".1 .1 10.1.37.1", 24), "10.1.37.1")
    expect("bad token", ips(".300 x", 24), "bad(.300) bad(x)")
    expect("outside", String(TargetParser.parse(".36.5", base: base, prefix: 24).targets.first?.insideNetwork ?? true), "false")
    expect("inside /23", String(TargetParser.parse(".36.5", base: base, prefix: 23).targets.first?.insideNetwork ?? false), "true")
    expect("no base", TargetParser.parse(".1", base: nil, prefix: 24).targets.first?.problem ?? "nil", "needs the remote machine's address")
    expect("cap", String(TargetParser.parse("0-255", base: base, prefix: 24).targets.count), String(TargetParser.maxTargets))
    // The evening reset of the incident number: the most recent 7 pm.
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "America/Chicago")!
    let fmt = ISO8601DateFormatter()
    fmt.timeZone = cal.timeZone
    let at = { (s: String) in fmt.date(from: s)! }
    expect("reset before 7pm", fmt.string(from: AppState.lastIncidentReset(before: at("2026-11-25T18:59:00-06:00"), calendar: cal)), "2026-11-24T19:00:00-06:00")
    expect("reset at 7pm", fmt.string(from: AppState.lastIncidentReset(before: at("2026-11-25T19:00:00-06:00"), calendar: cal)), "2026-11-25T19:00:00-06:00")
    expect("reset morning", fmt.string(from: AppState.lastIncidentReset(before: at("2026-11-26T08:00:00-06:00"), calendar: cal)), "2026-11-25T19:00:00-06:00")
    let reading = SessionProbe.parse("PS C:\\> junk\nSPEEDYBOT 10.1.37.46/23 gw=10.1.36.1 host=LAB-ROOM12 pub=203.0.113.9\nPS C:\\>")
    expect("probe ip", reading?.ip.description ?? "nil", "10.1.37.46")
    expect("probe prefix", String(reading?.prefix ?? -1), "23")
    expect("probe gw", reading?.gateway ?? "nil", "10.1.36.1")
    expect("probe host", reading?.host ?? "nil", "LAB-ROOM12")
    expect("probe pub", reading?.publicIP ?? "nil", "203.0.113.9")
    let ocr = SessionProbe.parse("SPEEDY BOT 10.1.2.3 / 24 gw=10.1.2.1 host=PC1 pub=none")
    expect("ocr spaced", "\(ocr?.ip.description ?? "nil")/\(ocr?.prefix ?? -1) \(ocr?.publicIP ?? "nopub")", "10.1.2.3/24 nopub")
    expect("script echo ignored", SessionProbe.parse("$l='SPEEDYBOT '+$a.IPAddress") == nil ? "nil" : "match", "nil")
    expect("command", PingCommand.arp.line(ip: "1.2.3.4", port: 443, custom: ""), "ping -n 1 1.2.3.4 | Out-Null; arp -a 1.2.3.4")
    expect("custom", PingCommand.custom.line(ip: "1.2.3.4", port: 443, custom: "ping -l 1400 {ip} -t"), "ping -l 1400 1.2.3.4 -t")
    expect("custom no placeholder", PingCommand.custom.line(ip: "1.2.3.4", port: 443, custom: "tracert"), "tracert 1.2.3.4")
    expect("session name", SessionWindow(pid: 1, windowID: 1, title: "ScreenConnect - LAB-ROOM12 - Connected", bounds: .zero).name, "LAB-ROOM12")
    expect("unifi url", UniFiConfig.normalize("unifi.example.com/"), "https://unifi.example.com")
    let link = { (s: String) in SpeedyLink.action(of: URL(string: s)!)?.rawValue ?? "nil" }
    expect("link toggle", link("speedybot://toggle"), "toggle")
    expect("link opaque", link("speedybot:toggle"), "toggle")
    expect("link triple slash", link("speedybot:///off"), "off")
    expect("link case", link("SPEEDYBOT://Auto"), "auto")
    expect("link alias", link("speedybot://disable"), "off")
    expect("link multiping", link("speedybot://multiping"), "multiping")
    expect("link 1password setup", [link("speedybot://setup-1password"), link("speedybot://1password")].joined(separator: " "), "setup-1password setup-1password")
    expect("link bare", link("speedybot://"), "start")
    expect("link unknown", link("speedybot://typeit"), "nil")
    expect("link other scheme", link("https://toggle"), "nil")
    let pressDir = FileManager.default.temporaryDirectory.appendingPathComponent("speedybot-selftest-\(getpid())", isDirectory: true)
    try? FileManager.default.createDirectory(at: pressDir, withIntermediateDirectories: true)
    let press = { (key: String, body: String?) -> String in
        if let body { try? body.write(to: pressDir.appendingPathComponent(key), atomically: true, encoding: .utf8) }
        return KeypadPress.consume(key, in: pressDir) ? "yes" : "no"
    }
    let nowMs = String(Int(Date().timeIntervalSince1970 * 1000))
    expect("press fresh", press("type", nowMs), "yes")
    expect("press used up", press("type", nil), "no")
    expect("press missing", press("capture", nil), "no")
    expect("press stale", press("paste", String(Int(Date().timeIntervalSince1970 * 1000) - 10_000)), "no")
    expect("press junk", press("pastesend", "hello"), "no")
    try? FileManager.default.removeItem(at: pressDir)
    let shot = { (a: String, b: String) in ScreenshotPasteController.sameCapture(URL(fileURLWithPath: "/s/" + a), URL(fileURLWithPath: "/s/" + b)) ? "same" : "own" }
    expect("second display", shot("Screenshot 2026-10-26 at 9.15.32 PM.png", "Screenshot 2026-10-26 at 9.15.32 PM (2).png"), "same")
    expect("next screenshot", shot("Screenshot 2026-10-26 at 9.15.32 PM.png", "Screenshot 2026-10-26 at 9.15.33 PM.png"), "own")
    expect("same file", shot("Screenshot 2026-10-26 at 9.15.32 PM.png", "Screenshot 2026-10-26 at 9.15.32 PM.png"), "own")
    let w = { (ip: String, c: PingCommand) in LaunchScript.Window(ip: IPv4(ip)!, command: c) }
    expect("launch one", LaunchScript.directRunLine([w("10.1.37.4", .pingForever)], port: 443, custom: "", tile: .off) ?? "nil",
           "powershell -NoExit -Command \"ping -t 10.1.37.4\"")
    expect("launch loop", LaunchScript.directRunLine([w("10.1.37.4", .pingForever), w("10.1.37.5", .pingForever), w("10.1.37.9", .pingForever)], port: 443, custom: "", tile: .off) ?? "nil",
           "powershell -Command \"foreach($i in 4,5,9){start powershell ('-NoExit -Command ping -t 10.1.37.'+$i)}\"")
    expect("launch mixed", LaunchScript.body([w("10.1.37.4", .pingForever), w("10.1.37.5", .tracert), w("10.0.0.7", .pingForever)], port: 443, custom: "", tile: .off),
           "start powershell '-NoExit -Command ping -t 10.1.37.4';start powershell '-NoExit -Command tracert -d 10.1.37.5';start powershell '-NoExit -Command ping -t 10.0.0.7'")
    expect("launch arp loop", LaunchScript.statements([w("10.1.37.4", .arp), w("10.1.37.5", .arp)], port: 443, custom: "").joined(separator: ";"),
           "foreach($i in 4,5){start powershell ('-NoExit -Command ping -n 1 10.1.37.'+$i+' | Out-Null; arp -a 10.1.37.'+$i)}")
    expect("launch custom quote", LaunchScript.statements([w("10.1.37.4", .custom)], port: 443, custom: "ping -t {ip} -l 1400 'x'").joined(separator: ";"),
           "start powershell '-NoExit -Command ping -t 10.1.37.4 -l 1400 ''x'''")
    let tiled = LaunchScript.body([w("10.1.37.4", .ping), w("10.1.37.5", .ping)], port: 443, custom: "", tile: .stacked)
    expect("tile not direct", LaunchScript.directRunLine([w("10.1.37.4", .ping)], port: 443, custom: "", tile: .stacked) ?? "nil", "nil")
    expect("tile baseline", tiled.hasPrefix(LaunchScript.handles) ? "yes" : "no", "yes")
    expect("tile call", tiled.contains("-lt 2 -and $t -lt 40);[U.W]::TileWindows(0,1,0,$n.Count,[IntPtr[]]$n)}catch{") && tiled.hasSuffix("$x.TileHorizontally()}else{$x.TileVertically()}}") ? "yes" : "no", "yes")
    expect("tile no double quotes", tiled.contains("\"") ? "has quotes" : "clean", "clean")
    expect("tile no percent signs", tiled.contains("%") ? "has percent" : "clean", "clean")
    let many = (1...8).map { w("10.0.\($0).1", .pingForever) }   // eight lone addresses: well past the Run dialog's limit
    expect("long goes the other way", LaunchScript.directRunLine(many, port: 443, custom: "", tile: .off) ?? "nil", "nil")
    expect("two groups still direct", LaunchScript.directRunLine([w("10.1.37.4", .ping), w("10.1.37.5", .ping), w("10.1.36.9", .ping)], port: 443, custom: "", tile: .off) ?? "nil",
           "powershell -Command \"foreach($i in 4,5){start powershell ('-NoExit -Command ping 10.1.37.'+$i)};start powershell '-NoExit -Command ping 10.1.36.9'\"")
    expect("marker open", SessionProbe.marker("PS C:\\> x\nSB7342 OPEN\n", token: "7342", word: "OPEN") ? "yes" : "no", "yes")
    expect("marker spaced", SessionProbe.marker("SB 7342OPEN", token: "7342", word: "OPEN") ? "yes" : "no", "yes")
    expect("marker other", SessionProbe.marker("SB7342 RUN", token: "7342", word: "OPEN") ? "yes" : "no", "no")
    expect("probe script short enough for a prompt, no quotes/percent", SessionProbe.script.contains("\"") || SessionProbe.script.contains("%") ? "bad" : "ok", "ok")
    let split = SessionProbe.parse("SPEEDYBOT\n10.1.37.46/23 gw=10.1.36.1\nhost=LAB-ROOM12 pub=")
    expect("probe split lines", "\(split?.ip.description ?? "nil")/\(split?.prefix ?? -1) \(split?.gateway ?? "nogw") \(split?.host ?? "nohost") \(split?.publicIP ?? "nopub")", "10.1.37.46/23 10.1.36.1 LAB-ROOM12 nopub")
    // ⌘Space and ⌘Tab for the session: which key events are kept from this Mac, and where the pointer counts as
    // being on the session.
    do {
        let cmd = SessionKeyRouter.command, shift = SessionKeyRouter.shift, opt = SessionKeyRouter.option, ctrl = SessionKeyRouter.control
        let tab = UInt16(kVK_Tab), space = UInt16(kVK_Space), q = UInt16(kVK_ANSI_Q), h = UInt16(kVK_ANSI_H)
        expect("modifier bits", [cmd, shift, ctrl, opt].map { String($0) }.joined(separator: " "),
               [CGEventFlags.maskCommand, .maskShift, .maskControl, .maskAlternate].map { String($0.rawValue) }.joined(separator: " "))
        expect("shortcut keys", "\(SystemShortcut.spotlight.keyCode) \(SystemShortcut.appSwitcher.keyCode)", "\(space) \(tab)")
        struct Step {
            var kind: SessionKeyRouter.Kind, key: UInt16, flags: UInt64, repeats = false, late = false
        }
        func down(_ key: UInt16, _ flags: UInt64, repeats: Bool = false, late: Bool = false) -> Step {
            Step(kind: .keyDown, key: key, flags: flags, repeats: repeats, late: late)
        }
        func up(_ key: UInt16, _ flags: UInt64) -> Step { Step(kind: .keyUp, key: key, flags: flags) }
        func mods(_ flags: UInt64) -> Step { Step(kind: .flagsChanged, key: 55, flags: flags) }
        func letter(_ verdict: SessionKeyRouter.Verdict) -> String { verdict == .redirect ? "R" : verdict == .swallow ? "x" : "-" }
        /// One letter per event: R = sent to the session, x = sent nowhere, - = left to this Mac. `over`: is the
        /// pointer over the session at each event (the last answer repeats). Then how often that was asked, and
        /// the keys the session still holds.
        func route(_ steps: [Step], over: [Bool], shortcuts: [SystemShortcut] = [.spotlight, .appSwitcher], guarded: Set<UInt16> = []) -> String {
            var router = SessionKeyRouter(shortcuts: shortcuts, guarded: guarded)
            var asked = 0
            let out = steps.enumerated().map { i, s in
                letter(router.handle(s.kind, keyCode: s.key, flags: s.flags, isRepeat: s.repeats, late: s.late) { asked += 1; return over[min(i, over.count - 1)] })
            }.joined()
            return out + " asked=\(asked) down=\(router.reset())"
        }
        let cmdDown = mods(cmd), cmdUp = mods(0)
        // Over the session the Tab goes there; Command itself is never taken.
        expect("cmd-tab remote", route([cmdDown, down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "-RR- asked=1 down=[]")
        expect("cmd-tab local", route([cmdDown, down(tab, cmd), up(tab, cmd), cmdUp], over: [false]), "---- asked=1 down=[]")
        expect("cmd-space remote", route([cmdDown, down(space, cmd), up(space, cmd), cmdUp], over: [true]), "-RR- asked=1 down=[]")
        // One hold of Command is one decision, wherever the pointer goes meanwhile; a new hold decides again.
        expect("latched remote", route([cmdDown, down(tab, cmd), up(tab, cmd), down(tab, cmd), up(tab, cmd), cmdUp], over: [true, true, true, false]), "-RRRR- asked=1 down=[]")
        expect("latched local", route([cmdDown, down(tab, cmd), up(tab, cmd), down(tab, cmd), up(tab, cmd), cmdUp], over: [false, false, false, true]), "------ asked=1 down=[]")
        expect("new hold", route([cmdDown, down(tab, cmd), up(tab, cmd), cmdUp, cmdDown, down(tab, cmd), up(tab, cmd), cmdUp], over: [true, true, true, true, false]), "-RR----- asked=2 down=[]")
        expect("tab then space", route([cmdDown, down(tab, cmd), up(tab, cmd), down(space, cmd), up(space, cmd), cmdUp], over: [false, false, false, true]), "------ asked=1 down=[]")
        // Shift joins mid-hold (backwards through the switcher).
        expect("shift-cmd-tab", route([cmdDown, down(tab, cmd), up(tab, cmd), mods(cmd | shift), down(tab, cmd | shift), up(tab, cmd | shift), mods(cmd), cmdUp], over: [true]), "-RR-RR-- asked=1 down=[]")
        // A held key repeats. For the session it counts once; a key that was down before Command is no shortcut
        // at all, and the rest of that hold is this Mac's.
        expect("repeat counts once", route([cmdDown, down(tab, cmd), down(tab, cmd, repeats: true), down(tab, cmd, repeats: true), up(tab, cmd), cmdUp], over: [true]), "-RxxR- asked=1 down=[]")
        expect("held before command", route([down(space, 0), cmdDown, down(space, cmd, repeats: true), down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "------ asked=0 down=[]")
        expect("held through a remote hold", route([down(space, 0), cmdDown, down(tab, cmd), down(space, cmd, repeats: true), up(space, cmd), up(tab, cmd), cmdUp], over: [true]), "--Rx-R- asked=1 down=[]")
        // A press that arrives too late to be sure this Mac has not acted on it stays here, with the rest of the hold.
        expect("late", route([cmdDown, down(tab, cmd, late: true), up(tab, cmd), down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "------ asked=0 down=[]")
        // In a hold the session already has, a late press goes nowhere (passed on, this Mac's switcher would open
        // over the remote one), and the hold stays the session's.
        expect("late in the session's hold", route([cmdDown, down(tab, cmd), up(tab, cmd), down(tab, cmd, late: true), up(tab, cmd), down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "-RRxxRR- asked=1 down=[]")
        expect("a late repeat of a key that was down before the session's hold", route([down(space, 0), cmdDown, down(tab, cmd), down(space, cmd, repeats: true, late: true), up(space, cmd), up(tab, cmd), cmdUp], over: [true]), "--Rx-R- asked=1 down=[]")
        expect("late, with the same key still held for the session", route([cmdDown, down(tab, cmd), down(tab, cmd, late: true), up(tab, cmd), down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "-RxRRR- asked=1 down=[]")
        // How long ago a key event happened, read off its stamp: in the clock's ticks (keys from the keyboard itself,
        // as reported for Apple silicon, where a tick is 125/3 ns) or in nanoseconds (keys a program enters).
        // An hour after startup, on Apple silicon unless said otherwise:
        let hourNanos: UInt64 = 3_600_000_000_000, hourTicks: UInt64 = 86_400_000_000
        func aged(_ stamp: UInt64, numer: UInt32 = 125, denom: UInt32 = 3, nowTicks: UInt64 = hourTicks) -> String {
            guard let age = EventAge.of(stamp: stamp, nowNanos: hourNanos, nowTicks: nowTicks, tickNumer: numer, tickDenom: denom) else { return "nil" }
            return "\(age.nanoseconds / 1_000_000)ms \(age.unit.rawValue)"
        }
        expect("how old a key event is, by its stamp in either unit",
               [aged(hourNanos - 10_000_000), aged(hourTicks - 240_000), aged(hourTicks - 7_200_000), aged(hourNanos - 300_000_000),
                aged(0), aged(hourNanos + 5_000), aged(hourNanos - 10_000_000, numer: 1, denom: 1, nowTicks: hourNanos)].joined(separator: " | "),
               "10ms nanoseconds | 10ms ticks | 300ms ticks | 300ms nanoseconds | nil | 0ms nanoseconds | 10ms nanoseconds")
        // A shortcut key is let go and nobody saw it go down in this hold: its press came in the same instant as
        // Command, before the keys were being watched, and this Mac acted on it. The rest of that hold stays here
        // without asking; the next hold is asked about again.
        expect("a release without its press", route([cmdDown, up(tab, cmd), down(tab, cmd), up(tab, cmd), down(space, cmd), up(space, cmd), cmdUp], over: [true]), "------- asked=0 down=[]")
        expect("the hold after such a release", route([cmdDown, up(tab, cmd), cmdUp, cmdDown, down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "----RR- asked=1 down=[]")
        // Not so when the press did come by (with other modifiers, say), for a key that is no shortcut's, or for a
        // key the session was given in the hold before.
        expect("a press with other modifiers is a press", route([mods(cmd | opt), down(space, cmd | opt), up(space, cmd | opt), mods(cmd), down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "----RR- asked=1 down=[]")
        expect("another key's release", route([cmdDown, up(q, cmd), down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "--RR- asked=1 down=[]")
        expect("the release of a key from the hold before", route([cmdDown, down(tab, cmd), cmdUp, cmdDown, up(tab, cmd), down(space, cmd), up(space, cmd), cmdUp], over: [true]), "-R--RRR- asked=2 down=[]")
        expect("a release without its press, only the other shortcut switched on", route([cmdDown, up(tab, cmd), down(space, cmd), up(space, cmd), cmdUp], over: [true], shortcuts: [.spotlight]), "--RR- asked=1 down=[]")
        // A release follows its press: to the session when Command came up first, to this Mac when the press stayed here.
        expect("command up first", route([cmdDown, down(tab, cmd), cmdUp, up(tab, 0)], over: [true]), "-R-R asked=1 down=[]")
        expect("local press, local release", route([cmdDown, down(tab, cmd), cmdUp, cmdDown, up(tab, cmd), cmdUp], over: [false]), "------ asked=1 down=[]")
        // The session app's own ⌘Q and ⌘H: held back while the session has the hold, untouched otherwise.
        expect("quit and hide held back", route([cmdDown, down(q, cmd), up(q, cmd), down(tab, cmd), down(q, cmd), down(q, cmd, repeats: true), up(q, cmd), down(h, cmd), up(h, cmd), up(tab, cmd), cmdUp], over: [true], guarded: [q, h]), "---RxxxxxR- asked=1 down=[]")
        expect("not on this Mac's hold", route([cmdDown, down(tab, cmd), down(q, cmd), up(q, cmd), up(tab, cmd), cmdUp], over: [false], guarded: [q, h]), "------ asked=1 down=[]")
        // Also with Shift still down from stepping backwards (⇧⌘Q is this Mac's Log Out), or anything else held.
        expect("held back with other modifiers too", route([cmdDown, down(tab, cmd), mods(cmd | shift), down(q, cmd | shift), up(q, cmd | shift), mods(cmd | opt), down(h, cmd | opt), up(h, cmd | opt), mods(cmd), up(tab, cmd), cmdUp], over: [true], guarded: [q, h]), "-R-xx-xx-R- asked=1 down=[]")
        // A press that was let through before the session had the hold: its repeats are dropped, its release follows it.
        expect("a repeat of a press that was let through", route([cmdDown, down(h, cmd), down(tab, cmd), down(h, cmd, repeats: true), up(h, cmd), up(tab, cmd), cmdUp], over: [true], guarded: [q, h]), "--Rx-R- asked=1 down=[]")
        // Nothing else is touched: other keys, plain Tab and Space, the same keys with other modifiers (⌃Space is the
        // Password key), and only the shortcuts that are switched on.
        expect("other keys", route([cmdDown, down(q, cmd), up(q, cmd), down(tab, cmd), down(q, cmd), up(q, cmd), up(tab, cmd), cmdUp], over: [true]), "---R--R- asked=1 down=[]")
        expect("plain keys", route([down(tab, 0), up(tab, 0), down(space, 0), up(space, 0)], over: [true]), "---- asked=0 down=[]")
        expect("other modifiers", route([down(space, ctrl), down(space, cmd | opt), down(tab, cmd | ctrl), down(space, cmd | shift), down(tab, cmd | opt)], over: [true]), "----- asked=0 down=[]")
        expect("caps lock, fn, number pad", route([down(space, cmd | 0x10000 | 0x800000 | 0x200000 | 0x100), up(space, cmd | 0x10000)], over: [true]), "RR asked=1 down=[]")
        expect("spotlight only", route([cmdDown, down(tab, cmd), up(tab, cmd), down(space, cmd), up(space, cmd), cmdUp], over: [true], shortcuts: [.spotlight]), "---RR- asked=1 down=[]")
        expect("none switched on", route([cmdDown, down(tab, cmd), down(space, cmd)], over: [true], shortcuts: []), "--- asked=0 down=[]")
        // A key still down when the taps go away is reported, so it can be let go on the remote.
        expect("still down", route([cmdDown, down(tab, cmd), down(space, cmd)], over: [true]), "-RR asked=1 down=[48, 49]")
        // A screenshot started in this hold (⇧⌘4): what follows is the screenshot's, Space above all, and nobody is
        // asked. The next hold is asked again; other keys with ⇧⌘ change nothing, nor do the digits on their own.
        let three = UInt16(kVK_ANSI_3), four = UInt16(kVK_ANSI_4), five = UInt16(kVK_ANSI_5), six = UInt16(kVK_ANSI_6), right = UInt16(kVK_RightArrow)
        expect("screenshot keys", SessionKeyRouter.screenshotKeys.sorted().map { String($0) }.joined(separator: " "), [three, four, five, six].sorted().map { String($0) }.joined(separator: " "))
        expect("screenshot, then space", route([cmdDown, mods(cmd | shift), down(four, cmd | shift), up(four, cmd | shift), mods(cmd), down(space, cmd), up(space, cmd), cmdUp], over: [true]), "-------- asked=0 down=[]")
        expect("screenshot to the clipboard, then tab", route([mods(cmd | shift | ctrl), down(three, cmd | shift | ctrl), up(three, cmd | shift | ctrl), mods(cmd), down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "------- asked=0 down=[]")
        expect("the hold after a screenshot", route([cmdDown, mods(cmd | shift), down(five, cmd | shift), up(five, cmd | shift), cmdUp, cmdDown, down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "------RR- asked=1 down=[]")
        expect("a screenshot key once the session has the hold", route([cmdDown, down(tab, cmd), up(tab, cmd), mods(cmd | shift), down(four, cmd | shift), up(four, cmd | shift), mods(cmd), down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "-RR----RR- asked=1 down=[]")
        expect("other keys with shift leave the hold open", route([cmdDown, mods(cmd | shift), down(right, cmd | shift), up(right, cmd | shift), mods(cmd), down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "-----RR- asked=1 down=[]")
        expect("the digits without shift", route([cmdDown, down(four, cmd), up(four, cmd), down(tab, cmd), up(tab, cmd), cmdUp], over: [true]), "---RR- asked=1 down=[]")

        // The key tap is only on while a hold of Command may still go to the session, or a taken key is down.
        var router = SessionKeyRouter(shortcuts: [.spotlight, .appSwitcher], guarded: [q])
        func feed(_ s: Step, over: Bool) -> String {
            let verdict = router.handle(s.kind, keyCode: s.key, flags: s.flags, isRepeat: s.repeats, late: s.late) { over }
            return letter(verdict) + (router.wantsKeys ? "1" : "0")
        }
        expect("asks before command", String(router.needsDecision(.keyDown, keyCode: tab, flags: cmd)), "true")
        expect("no question for a repeat, a release or another key",
               [router.needsDecision(.keyDown, keyCode: tab, flags: cmd, isRepeat: true), router.needsDecision(.keyUp, keyCode: tab, flags: cmd),
                router.needsDecision(.keyDown, keyCode: q, flags: cmd), router.needsDecision(.flagsChanged, keyCode: 55, flags: cmd)].map { String($0) }.joined(separator: " "),
               "false false false false")
        expect("key tap: this Mac's hold", [feed(cmdDown, over: false), feed(down(tab, cmd), over: false), feed(up(tab, cmd), over: false), feed(cmdUp, over: false)].joined(separator: " "), "-1 -0 -0 -0")
        expect("key tap: the session's hold", [feed(cmdDown, over: true), feed(down(tab, cmd), over: true), feed(down(q, cmd), over: true), feed(cmdUp, over: true), feed(up(tab, 0), over: true), feed(up(q, 0), over: true)].joined(separator: " "), "-1 R1 x1 -1 R1 x0")
        // A hold that began before anyone was watching stays with this Mac; the next one is asked about again.
        _ = feed(cmdDown, over: true)
        router.keepLocal()
        expect("hold under way", "\(router.wantsKeys) \(router.needsDecision(.keyDown, keyCode: tab, flags: cmd)) \(feed(down(tab, cmd), over: true)) \(feed(up(tab, cmd), over: true)) \(feed(cmdUp, over: true))", "false false -0 -0 -0")
        expect("the hold after it", "\(feed(cmdDown, over: true)) \(router.needsDecision(.keyDown, keyCode: tab, flags: cmd)) \(feed(down(tab, cmd), over: true)) \(router.needsDecision(.keyDown, keyCode: space, flags: cmd))", "-1 true R1 false")
        // Releases that never came by (a password field took the keyboard): the session is told about its keys.
        _ = feed(down(space, cmd), over: true)
        _ = feed(down(q, cmd), over: true)
        let gone = router.dropReleased { $0 == tab }
        expect("lost releases", "\(gone) \(router.down) \(feed(up(q, cmd), over: true)) \(feed(up(space, cmd), over: true)) \(feed(up(tab, cmd), over: true)) \(feed(cmdUp, over: true))", "[49] [48] -1 -1 R1 -0")
        // Once a screenshot has begun the key tap has nothing left to watch for in that hold.
        expect("key tap: off once a screenshot has begun", [feed(cmdDown, over: true), feed(mods(cmd | shift), over: true), feed(down(four, cmd | shift), over: true), feed(up(four, cmd | shift), over: true), feed(cmdUp, over: true)].joined(separator: " "), "-1 -1 -0 -0 -0")
        // Which keys the session is holding (the watcher asks, to tell a key it never saw go down).
        let taken = [feed(cmdDown, over: true), feed(down(tab, cmd), over: true)].joined(separator: " ")
        let heldNow = "\(router.holds(tab)) \(router.holds(space))"
        let letGo = [feed(up(tab, cmd), over: true), feed(cmdUp, over: true)].joined(separator: " ")
        expect("a taken key is held until its release", "\(taken) \(heldNow) \(letGo) \(router.holds(tab))", "-1 R1 true false R1 -0 false")
        // A release without its press closes the hold for the session, and the key tap has nothing left to watch.
        expect("key tap: off once a key is let go that nobody saw go down",
               "\(feed(cmdDown, over: true)) \(router.holdIsOpen) \(feed(up(tab, cmd), over: true)) \(router.holdIsOpen) \(router.needsDecision(.keyDown, keyCode: space, flags: cmd)) \(feed(cmdUp, over: true))",
               "-1 true -0 false false -0")
        // Which keys being down is accounted for (the taps ask, to tell a key whose press never came by): one whose
        // press came by in this hold, whatever was held with it, and one that was taken and is still down.
        let seenInHold = "\(feed(cmdDown, over: true)) \(router.knows(tab)) \(feed(down(tab, cmd | opt), over: true)) \(router.knows(tab)) \(router.holds(tab)) \(feed(up(tab, cmd | opt), over: true)) \(router.holdIsOpen)"
        let seenAfterwards = "\(feed(down(space, cmd), over: true)) \(feed(cmdUp, over: true)) \(router.knows(tab)) \(router.knows(space)) \(feed(up(space, 0), over: true)) \(router.knows(space))"
        expect("which presses are accounted for", "\(seenInHold) | \(seenAfterwards)", "-1 false -1 true false -1 true | R1 -1 false true R0 false")

        // Where the pointer is. The session app is process 7, Speedy Bot 99; windows are listed front to back.
        typealias W = SessionPointer.Window
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        func found(_ x: Double, _ y: Double, _ list: [W], displays: [CGRect] = [screen]) -> SessionPointer.Located {
            SessionPointer.locate(CGPoint(x: x, y: y), client: 7, in: list, displays: displays, me: 99)
        }
        func cause(_ x: Double, _ y: Double, _ list: [W]) -> String { found(x, y, list).cause.map(SessionPointer.describe) ?? "none" }
        func spot(_ x: Double, _ y: Double, _ list: [W]) -> String { "\(found(x, y, list).place)" }
        let session = W(id: 70, pid: 7, bounds: CGRect(x: 100, y: 100, width: 1200, height: 800), title: "ScreenConnect - LAB-ROOM12 - Connected")
        let chat = W(id: 71, pid: 7, bounds: CGRect(x: 900, y: 300, width: 500, height: 400), title: "Chat - LAB-ROOM12")
        let helper = W(id: 72, pid: 7, bounds: CGRect(x: 0, y: 0, width: 60, height: 20))
        let other = W(id: 90, pid: 9, owner: "Notes", bounds: CGRect(x: 1000, y: 50, width: 600, height: 600), title: "Notes")
        // What every Mac has on screen (measured on macOS 15, 26 and 27): the Dock's see-through window over the
        // whole display, the menu bar, and the icons in it.
        let dock = W(id: 20, pid: 2, owner: "Dock", layer: 20, bounds: screen)
        let menuBar = W(id: 21, pid: 3, owner: "Window Server", layer: 24, bounds: CGRect(x: 0, y: 0, width: 1728, height: 30), title: "Menubar")
        let spotlightIcon = W(id: 22, pid: 4, owner: "Spotlight", layer: 25, bounds: CGRect(x: 1500, y: 0, width: 30, height: 30))
        let unseen = W(id: 91, pid: 9, alpha: 0, bounds: screen)
        let desk = [spotlightIcon, menuBar, dock, unseen]
        expect("over the session", spot(500, 500, desk + [helper, session, other]), "session")
        expect("beside the session", spot(50, 500, desk + [helper, session, other]), "elsewhere")
        expect("over another app behind it", spot(1500, 200, desk + [session, other]), "elsewhere")
        expect("another app's window in front", spot(1100, 200, desk + [other, session]), "otherApp")
        expect("session beside that window", spot(500, 500, desk + [other, session]), "session")
        expect("chat in front", spot(500, 500, desk + [chat, session]), "chatWindow")
        expect("chat behind", spot(1000, 400, desk + [session, chat]), "session")
        // The session app's untitled windows are helpers when titles can be read; one with another name is not a session.
        let panel = W(id: 73, pid: 7, bounds: CGRect(x: 300, y: 300, width: 500, height: 400))
        expect("untitled helper in front", spot(500, 500, desk + [panel, session]), "session")
        expect("another titled window in front", spot(500, 500, desk + [W(id: 74, pid: 7, bounds: panel.bounds, title: "Preferences"), session]), "chatWindow")
        // Without the Screen Recording permission no title can be read, and the size has to do.
        var nameless = session
        nameless.title = ""
        expect("names unreadable", spot(500, 500, desk + [nameless, other]), "session")
        expect("names unreadable, small window in front", spot(500, 500, desk + [W(id: 75, pid: 7, bounds: CGRect(x: 400, y: 400, width: 380, height: 260)), nameless]), "chatWindow")
        expect("no session window", spot(500, 500, desk + [other, helper]), "noWindow")
        // A session that is over keeps its window; the title says so, and ⌘Tab has to get the tech away from it.
        for state in ["Disconnected", "Stopped", "stopped"] {
            expect("ended (\(state))", spot(500, 500, desk + [W(id: 70, pid: 7, bounds: session.bounds, title: "ScreenConnect - LAB-ROOM12 - \(state)"), other]), "ended")
        }
        expect("a state nobody has seen yet counts as connected", spot(500, 500, desk + [W(id: 70, pid: 7, bounds: session.bounds, title: "ScreenConnect - LAB-ROOM12 - Waiting"), other]), "session")
        expect("a name that ends like a state", "\(SessionPointer.hasEnded("ScreenConnect - Stopped")) \(SessionPointer.hasEnded("ScreenConnect - Stopped - Connected")) \(SessionPointer.hasEnded(""))", "false false false")
        expect("the connected session behind an ended one", spot(500, 500, desk + [W(id: 80, pid: 7, bounds: session.bounds, title: "ScreenConnect - FRONT-DESK - Disconnected"), session]), "ended")
        // This Mac's own things over the session: a menu, a notification, Speedy Bot's own note (which does not count).
        let menu = W(id: 23, pid: 5, owner: "Finder", layer: 101, bounds: CGRect(x: 400, y: 30, width: 260, height: 600))
        expect("a menu over it", spot(500, 500, [menu] + desk + [session]), "covered")
        expect("beside the menu", spot(800, 500, [menu] + desk + [session]), "session")
        expect("Speedy Bot's own note", spot(500, 500, [W(id: 99, pid: 99, layer: 25, bounds: menu.bounds)] + desk + [session]), "session")
        expect("the log says what was in the way", "\(cause(500, 500, [menu] + desk + [session])) | \(cause(1100, 200, desk + [other, session])) | \(cause(500, 500, desk + [session]))", "Finder, level 101, 260 × 600 | Notes, level 0, 600 × 600 | none")
        // The pointer's own picture can be a window of the system's, and then it is under the pointer wherever
        // that goes (measured). It covers nothing; what lies under it still does.
        let cursor = W(id: 26, pid: 3, owner: "Window Server", layer: SessionPointer.cursorLevel, bounds: CGRect(x: 495, y: 495, width: 17, height: 23))
        expect("the pointer's level is far above any ordinary window", String(SessionPointer.cursorLevel >= 2_000_000_000), "true")
        expect("the pointer's own picture", spot(500, 500, [cursor] + desk + [session]), "session")
        expect("a menu under the pointer's picture", spot(500, 500, [cursor, menu] + desk + [session]), "covered")
        // The screenshot tool (⇧⌘4, ⇧⌘5) lays a window over the whole screen, and leaves it there for seconds after
        // the screenshot is over (measured on macOS 15, 26 and 27). The list cannot tell the two apart, so that
        // window counts for nothing, like the Dock's. The small picture in the corner is only in the way where it is.
        let overlay = W(id: 27, pid: 8, owner: "Screenshot", layer: 24, bounds: screen)
        expect("the screenshot tool's window, during a screenshot or left over from one", "\(spot(500, 500, [overlay] + desk + [session])) \(spot(50, 500, [overlay] + desk + [session]))", "session elsewhere")
        let thumbnail = W(id: 29, pid: 8, owner: "Screenshot", layer: 24, bounds: CGRect(x: 1080, y: 760, width: 200, height: 130))
        expect("the corner picture afterwards", "\(spot(500, 500, [thumbnail] + desk + [session])) \(spot(1100, 800, [thumbnail] + desk + [session]))", "session covered")
        expect("another program's window over the whole screen", spot(500, 500, [W(id: 30, pid: 11, owner: "Zoom", layer: 25, bounds: screen)] + desk + [session]), "session")
        // This Mac's search is open: Spotlight up to macOS 26, Siri on macOS 27. Its icon in the menu bar is not that.
        expect("Spotlight open", spot(500, 500, [W(id: 24, pid: 4, owner: "Spotlight", layer: 23, bounds: CGRect(x: 564, y: 220, width: 600, height: 365))] + desk + [session]), "searchOpen")
        // On a MacBook with a notch at its densest display setting the menu bar, and the icon with it, is 44 points tall.
        let tallBar = W(id: 31, pid: 3, owner: "Window Server", layer: 24, bounds: CGRect(x: 0, y: 0, width: 1728, height: 44), title: "Menubar")
        expect("Spotlight's icon in a tall menu bar", spot(500, 500, [W(id: 32, pid: 4, owner: "Spotlight", layer: 25, bounds: CGRect(x: 1500, y: 0, width: 31, height: 44)), tallBar, dock, session]), "session")
        expect("Siri's search open", spot(500, 500, [W(id: 25, pid: 6, owner: "Siri", layer: 23, bounds: CGRect(x: 544, y: 220, width: 640, height: 57))] + desk + [session]), "searchOpen")
        // A session in full screen: nothing else is on screen until the pointer reaches the top edge, where the menu
        // bar comes down over it with a strip of the session app's own below (measured).
        let full = W(id: 76, pid: 7, bounds: screen, title: session.title)
        let strip = W(id: 77, pid: 7, bounds: CGRect(x: 0, y: 30, width: 1728, height: 32))
        expect("full screen", spot(500, 500, [full]), "session")
        expect("full screen, menu bar down", spot(500, 10, [menuBar, strip, full]), "covered")
        expect("full screen, on the strip", spot(500, 40, [menuBar, strip, full]), "session")
        expect("full screen above the windows", spot(500, 500, [W(id: 78, pid: 7, layer: 1000, bounds: screen)] + desk), "session")
        // The top edge of a screen is this Mac's even before the menu bar has come down, on every screen.
        expect("full screen, pointer at the top edge", "\(spot(500, 0, [full])) \(spot(500, 1.5, [full])) \(spot(500, 2, [full]))", "topEdge topEdge session")
        let second = CGRect(x: 1728, y: -200, width: 1920, height: 1080)
        let fullOnSecond = W(id: 79, pid: 7, bounds: second, title: session.title)
        expect("top edge of a second screen", "\(found(2500, -200, [fullOnSecond], displays: [screen, second]).place) \(found(2500, 0, [fullOnSecond], displays: [screen, second]).place)", "topEdge session")
        expect("second display", "\(found(2500, 500, desk + [W(id: 79, pid: 7, bounds: CGRect(x: 1728, y: 0, width: 1920, height: 1080), title: session.title)], displays: [screen, CGRect(x: 1728, y: 0, width: 1920, height: 1080)]).place)", "session")

        // Two things the window list cannot know: which app has the keyboard, and which window a click would reach.
        let list = desk + [helper, session, other]
        let onSession = found(500, 500, list)
        func settled(keyboard: pid_t?, under: Int?) -> String { "\(SessionPointer.settle(onSession, client: 7, keyboard: keyboard, under: under, in: list))" }
        expect("nothing known", settled(keyboard: nil, under: nil), "session")
        expect("both agree", settled(keyboard: 7, under: 70), "session")
        expect("a launcher has the keyboard", settled(keyboard: 12, under: 70), "keyboardElsewhere")
        expect("the session app's own window on top", settled(keyboard: 7, under: 72), "session")
        expect("the Dock is really there", settled(keyboard: 7, under: 20), "covered")
        expect("a window too new for the list", settled(keyboard: 7, under: 555), "covered")
        expect("no window found", settled(keyboard: 7, under: 0), "session")
        expect("never upgrades", "\(SessionPointer.settle(found(50, 500, list), client: 7, keyboard: 7, under: 70, in: list))", "elsewhere")
        let withCursor = [cursor] + list
        expect("the pointer's own picture is what a click would reach", "\(SessionPointer.settle(found(500, 500, withCursor), client: 7, keyboard: 7, under: 26, in: withCursor))", "session")
        // While a screenshot is being picked on macOS 27, the tool's shield is what a click would reach (measured:
        // "screencapture", level 1498, over the whole screen). Once the screenshot is over, the session window is.
        let picking = [W(id: 28, pid: 10, owner: "screencapture", layer: 1498, bounds: screen, title: "touchshield"), overlay] + list
        let leftOver = [overlay] + list
        expect("a screenshot being picked, and one that is over, by what a click would reach",
               "\(found(500, 500, picking).place) \(SessionPointer.settle(found(500, 500, picking), client: 7, keyboard: 7, under: 28, in: picking)) \(SessionPointer.settle(found(500, 500, leftOver), client: 7, keyboard: 7, under: 70, in: leftOver))",
               "session covered session")
        // When Accessibility does not say who has the keyboard, the window in front of all the others has to be the
        // session app's. (Another app came forward and the taps have not been told yet.) Speedy Bot's own do not count.
        let behind = desk + [other, session]
        let beside = found(500, 500, behind)
        func settledBehind(keyboard: pid_t?, in windows: [W]) -> String { "\(SessionPointer.settle(beside, client: 7, keyboard: keyboard, under: 70, in: windows, me: 99))" }
        expect("another app in front, keyboard not known", "\(beside.place) \(settledBehind(keyboard: nil, in: behind)) \(settledBehind(keyboard: 0, in: behind))", "session keyboardElsewhere keyboardElsewhere")
        expect("another app's window in front, the session has the keyboard", settledBehind(keyboard: 7, in: behind), "session")
        expect("Speedy Bot's own window in front, keyboard not known", settledBehind(keyboard: nil, in: desk + [W(id: 98, pid: 99, bounds: other.bounds, title: "Speedy Bot"), session]), "session")
        // A session in full screen above the ordinary windows is itself the window in front.
        let above = desk + [W(id: 78, pid: 7, layer: 1000, bounds: screen), other]
        expect("full screen above the windows, keyboard not known", "\(SessionPointer.settle(found(500, 500, above), client: 7, keyboard: nil, under: 78, in: above, me: 99))", "session")
        // A window in front of the session under the pointer can be see-through there: a meeting app's frame round a
        // shared window, an overlay that lets clicks through. When a click there would reach the session window (or
        // an ordinary window of the session app), the session has the pointer; when it would reach that window, the
        // session app's own menu or floating strip, or nobody says in time, that window is in the way.
        let frame = W(id: 33, pid: 12, owner: "zoom.us", layer: 3, bounds: CGRect(x: 96, y: 96, width: 1208, height: 808))
        let overlayApp = W(id: 34, pid: 13, owner: "Overlay", bounds: CGRect(x: 400, y: 400, width: 300, height: 300))
        let toolbar = W(id: 35, pid: 7, layer: 3, bounds: CGRect(x: 480, y: 480, width: 200, height: 30))
        let ownMenu = W(id: 36, pid: 7, layer: 101, bounds: CGRect(x: 400, y: 30, width: 260, height: 600))
        let ownHelper = W(id: 37, pid: 7, bounds: CGRect(x: 1400, y: 900, width: 100, height: 100))
        func through(_ front: W, under: Int?, keyboard: pid_t? = 7) -> String {
            let windows = [front] + desk + [ownHelper, session]
            return "\(found(500, 490, windows).place)>\(SessionPointer.settle(found(500, 490, windows), client: 7, keyboard: keyboard, under: under, in: windows))"
        }
        expect("a see-through window in front of the session",
               [through(frame, under: 70), through(frame, under: 33), through(frame, under: nil), through(frame, under: 70, keyboard: 12),
                through(overlayApp, under: 70), through(overlayApp, under: 34), through(toolbar, under: 35), through(menu, under: 23),
                through(ownMenu, under: 36), through(frame, under: 37)].joined(separator: " "),
               "covered>session covered>covered covered>covered covered>keyboardElsewhere otherApp>session otherApp>otherApp covered>covered covered>covered covered>covered covered>session")
        expect("a place found by where the pointer is stays", "\(SessionPointer.settle(found(500, 0, [full]), client: 7, keyboard: 7, under: 76, in: [full]))", "topEdge")
        // Without the Screen Recording permission the window list has no titles; Accessibility gives the title of the
        // session app's window that has the keyboard. Only a Chat window or an ended session changes the answer.
        let untitled = desk + [nameless, other]
        func titled(_ title: String?) -> String {
            "\(SessionPointer.settle(found(500, 500, untitled), client: 7, keyboard: 7, under: 70, focusedTitle: title, in: untitled))"
        }
        expect("the title of the window with the keyboard",
               [titled("ScreenConnect - LAB-ROOM12 - Disconnected"), titled("Chat - LAB-ROOM12"), titled("ScreenConnect - LAB-ROOM12 - Connected"), titled(""), titled(nil)].joined(separator: " "),
               "ended chatWindow session session session")
        // The ScreenConnect web page kept as an app of its own can carry the name; it is not a session app.
        expect("web pages kept as apps", ["com.apple.Safari.WebApp.5A1D0C2E-1F1B-4C0E-9C55-3E0D7A0B9A11", "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
                                          "com.microsoft.edgemac.app.abc", "com.google.Chrome.beta.app.abc", "com.microsoft.edgemac.Canary.app.abc",
                                          "com.screenconnect.client.0f6b1c", "com.google.Chrome", ""].map { SessionPointer.isWebApp(bundleID: $0) ? "y" : "n" }.joined(), "yyyyynnn")
    }
    for f in failures { print("FAIL \(f)") }
    // Shortcuts pressed in a session must not leave a bare Windows-key or Alt tap on the remote.
    expect("⌃Space safe on Windows", String(HotKeySpec.defaultPassword.leavesBareModifierTapOnRemote), "false")
    expect("⌃Space label", HotKeySpec.defaultPassword.label, HotKeySpec.defaultPasswordLabel)
    expect("⌥Space refused", String(HotKeySpec(keyCode: kVK_Space, carbonModifiers: optionKey).leavesBareModifierTapOnRemote), "true")
    // The Password key: which site a page is on, and which logins fit it.
    func line(_ text: String, _ top: Double) -> SessionProbe.Line { SessionProbe.Line(text: text, top: top) }
    expect("address bar read", OnePassword.pageHosts(in: [line("Sign In", 0.3), line("someone@example.net", 0.4), line("qsys.com/nc/login/my-qsc/", 0.13)]).joined(separator: " "), "qsys.com")
    expect("bar before page text", OnePassword.pageHosts(in: [line("see help.example.com for more", 0.05), line("https://portal.fm.example.com/login", 0.2)]).first ?? "", "portal.fm.example.com")
    expect("not files, mail or versions", OnePassword.pageHosts(in: [line("report.pdf", 0.1), line("first.last@corp.com", 0.1), line("v2.42.0", 0.1)]).joined(separator: " "), "")
    expect("device address", OnePassword.pageHosts(in: [line("Not secure  10.0.0.5:8080/login", 0.1)]).joined(separator: " "), "10.0.0.5")
    expect("www dropped", OnePassword.host(of: "https://WWW.Example.com/x") ?? "nil", "example.com")
    expect("search words are not sites", OnePassword.host(of: "qsys login") ?? "nil", "nil")
    expect("site of", [OnePassword.siteDomain("login.qsys.com"), OnePassword.siteDomain("a.b.co.uk"), OnePassword.siteDomain("10.0.0.5")].joined(separator: " "), "qsys.com b.co.uk 10.0.0.5")
    expect(".fm sites", ["fm.example.com", "portal.fm.example.com", "radio.fm", "google.com", "fmsomething.com", "notfm.example.com"].map { OnePassword.typesLocally(onHost: $0) ? "y" : "n" }.joined(), "yyynyn")
    let logins = [OnePassword.Item(id: "1", title: "Q-SYS Reflect", username: "a", vault: "V", urls: ["https://qsys.com/nc/login"]),
                  OnePassword.Item(id: "2", title: "Front Desk PC", username: "b", vault: "V", urls: ["https://desk.example.com"]),
                  OnePassword.Item(id: "3", title: "QSC other", username: "c", vault: "V", urls: ["https://my.qsys.com"])]
    let bySite = OnePassword.ranked(logins, session: "ScreenConnect - Front Desk - Connected", hosts: ["qsys.com"])
    expect("site first", bySite.items.map(\.id).joined() + " \(bySite.matched) \(bySite.host ?? "-")", "132 true qsys.com")
    let tenant = OnePassword.ranked([OnePassword.Item(id: "b", title: "Client B", username: "", vault: "V", urls: ["https://clientb.sharepoint.com"])],
                                    session: "", hosts: ["clienta.sharepoint.com"])
    expect("other customer's tenant listed, not chosen", "\(tenant.items.first?.id ?? "-") \(tenant.matched) \(tenant.host ?? "-")", "b false -")
    let pageText = OnePassword.ranked([OnePassword.Item(id: "k", title: "Bank", username: "", vault: "V", urls: ["https://bank.example.com"])],
                                      session: "", hosts: ["evil.example.net", "bank.example.com"])
    expect("page text never chooses", "\(pageText.matched) \(pageText.host ?? "-") \(pageText.read ?? "-")", "false - evil.example.net")
    let inside = OnePassword.ranked([OnePassword.Item(id: "q", title: "Q", username: "", vault: "V", urls: ["https://my.qsys.com/login"])],
                                    session: "", hosts: ["qsys.com"])
    expect("one inside the other", "\(inside.matched) \(inside.host ?? "-") \(inside.savedFor ?? "-")", "true qsys.com my.qsys.com")
    // Windows sign-in, admin prompt and lock screen, read off a session window (no web address on it).
    func windows(_ texts: [String]) -> String { WindowsPrompt.read(texts.enumerated().map { line($0.element, Double($0.offset) / 10) }).map { String(describing: $0) } ?? "nil" }
    expect("other user", windows(["Other user", "User name", "Password", "Sign in to: CORP", "How do I sign in to another domain?"]), "signIn(userBox: true)")
    expect("one user", windows(["LocalAdmin", "Password", "Sign-in options"]), "signIn(userBox: false)")
    expect("lock screen", windows(["3:40", "Wednesday, November 25"]), "lockScreen")
    expect("ctrl alt del", windows(["Press Ctrl+Alt+Delete to unlock."]), "ctrlAltDel")
    expect("uac", windows(["User Account Control", "Do you want to allow this app to make changes to your device?", "User name", "Password", "Yes", "No"]), "adminPrompt(userBox: true)")
    expect("pin", windows(["PIN", "I forgot my PIN", "Sign-in options"]), "pin")
    expect("web login is not Windows", windows(["Sign In", "Email Address", "Password", "Continue"]), "nil")
    // A PC that is already logged in: no Enter by itself on a page or a program's window that only sounds like a sign-in.
    func desktop(_ texts: [String], _ corner: [String]) -> String {
        let lines = texts.enumerated().map { line($0.element, Double($0.offset) / 10) } + corner.map { line($0, 0.97) }
        return WindowsPrompt.read(lines).map { String(describing: $0) } ?? "nil"
    }
    let page = ["Sign in to your account", "User name", "Password", "Reset password"]
    expect("page on a logged-in PC", [desktop(page, ["3:40 PM", "12/17/2026"]), desktop(page, ["Search"]), desktop(page, ["3:40 PM 12/17/2026"]), desktop(page + ["Recycle Bin"], [])].joined(separator: " "), "nil nil nil nil")
    expect("no lock screen over a desktop", desktop(["3:40", "Wednesday, November 25"], ["3:40 PM"]), "nil")
    expect("PIN and Ctrl+Alt+Delete over a desktop", [desktop(["Windows Security", "PIN", "I forgot my PIN", "OK"], ["3:40 PM"]), desktop(["Press Ctrl+Alt+Delete to unlock."], ["3:40 PM", "12/17/2026"])].joined(separator: " "), "pin ctrlAltDel")
    expect("another PC inside a Remote Desktop window", [desktop(["SERVER01 - Remote Desktop Connection", "3:40", "Thursday, December 17"], ["3:40 PM"]),
                                                         desktop(["SERVER01 - Remote Desktop Connection", "Administrator", "Password", "Sign-in options"], ["3:40 PM"])].joined(separator: " "), "lockScreen signIn(userBox: false)")
    expect("taskbar clocks", [["15:40", "2026-12-17"], ["3:40", "12/17"], ["15:40", "17.12.2026"]].map { desktop(["Thursday, December 17"], $0) }.joined(separator: " "), "nil nil nil")
    expect("Microsoft's page is not Windows", windows(["Sign in to your account", "Enter password", "Password", "Forgot my password"]), "nil")
    expect("credentials box", desktop(["Windows Security", "Enter network credentials", "User name", "Password", "OK"], ["3:40 PM"]), "credentials")
    func showing(_ texts: [String]) -> String { WindowsPrompt.showing(in: texts.enumerated().map { line($0.element, Double($0.offset) / 12) }).map { String(describing: $0) } ?? "nil" }
    expect("admin prompt over a browser", showing(["example.com", "User Account Control", "User name", "Password", "Yes"]), "adminPrompt(userBox: true)")
    expect("a site's sign-in is the site's", showing(["portal.example.com", "Sign in to Portal", "Password", "Reset password"]), "nil")
    expect("after the wake", [WindowsPrompt.afterWake([line("LocalAdmin", 0.5), line("Password", 0.6)]), WindowsPrompt.afterWake([line("3:40", 0.7)])].map { String(describing: $0) }.joined(separator: " "), "signIn(userBox: false) lockScreen")
    expect("a Mac on Microsoft's page stays a Mac", RemoteOS.classify([line("Thu Dec 17 1:11 PM", 0.01), line("login.example.com", 0.1), line("Sign in to Contoso", 0.4), line("Password", 0.5)])?.name ?? "nil", "Mac")
    expect("admin prompt over a desktop", desktop(["User Account Control", "User name", "Password", "Yes"], ["3:40 PM", "12/17/2026"]), "adminPrompt(userBox: true)")
    expect("sign-in inside a remote desktop window", desktop(["Other user", "User name", "Password", "Sign in to: CORP"], ["3:40 PM", "12/17/2026"]), "signIn(userBox: true)")
    func typedInto(_ kind: PickKind) -> String {
        switch kind.text(username: "u", password: "p", prompt: .credentials) { case .text(let t): return t.debugDescription; case .refuse: return "refused" }
    }
    // Line breaks in typed text: Shift+Enter, so a message is not sent at its first one; a sign-in keeps its Enter.
    if let keyMap = LayoutKeyMap.current() {
        var soft = TypingOptions()
        soft.softLineBreaks = true
        let enter = CGKeyCode(kVK_Return)
        func enters(_ o: TypingOptions) -> String {
            TextTyper.plan("a\nB\n\nc", keyMap: keyMap, options: o).keys.filter { $0.kind == .key && $0.keyCode == enter }
                .map { $0.flags.contains(.maskShift) ? "shift" : "plain" }.joined(separator: " ")
        }
        expect("line breaks in typed text", enters(soft), "shift shift shift")
        expect("line breaks in a sign-in or command", enters(TypingOptions()), "plain plain plain")
        let held = TextTyper.plan("a\nb", keyMap: keyMap, options: soft).keys.map(\.kind)
        expect("Shift goes down and up around the Enter", held.map { $0 == .shiftDown ? "down" : $0 == .shiftUp ? "up" : "key" }.joined(separator: " "), "key down key up key")
    }
    expect("tabs in copied text", [RemoteTypingController.tabsAsSpaces("user\tpw"), RemoteTypingController.tabsAsSpaces("a\tb\nc"), RemoteTypingController.tabsAsSpaces("\tx")].joined(separator: "|"), "user\tpw|a    b\nc|    x")
    if let keyMap = LayoutKeyMap.current() {
        var soft = TypingOptions()
        soft.softLineBreaks = true
        expect("which plans press Enter themselves", [TextTyper.plan("pw\n", keyMap: keyMap).pressesEnter, TextTyper.plan("a\nb", keyMap: keyMap, options: soft).pressesEnter, TextTyper.plan("pw", keyMap: keyMap).pressesEnter].map { $0 ? "y" : "n" }.joined(), "ynn")
    }
    expect("Shift let go in a hold this Mac took back", [KeyEventTap.stillHeld([.shift], physical: SessionKeyRouter.command), KeyEventTap.stillHeld([.shift, .alt], physical: SessionKeyRouter.command | SessionKeyRouter.shift)]
        .map { $0.sorted().map(\.rawValue).joined(separator: "+") }.joined(separator: "|"), "|shift")
    expect("credentials box typing", [typedInto(.auto), typedInto(.userAndPassword), typedInto(.passwordOnly)].joined(separator: " "), #""u\tp" "u\tp" refused"#)
    // Enter after a typed password: never / only when picked with Return / always; a Windows sign-in always, after the text.
    func enterAfter(_ kind: PickKind, _ prompt: WindowsPrompt?, byReturn: Bool, _ setting: PasswordEnter) -> String {
        guard case .text(let t) = kind.text(username: "u", password: "p", prompt: prompt) else { return "refused" }
        let (text, enter) = PasswordEnter.split(t, prompt: prompt, kind: kind, byReturn: byReturn, setting: setting)
        return text.debugDescription + (enter == nil ? "" : "+Enter")
    }
    expect("Enter after the password", [enterAfter(.passwordOnly, nil, byReturn: true, .never), enterAfter(.passwordOnly, nil, byReturn: true, .afterReturn),
                                        enterAfter(.passwordOnly, nil, byReturn: false, .afterReturn), enterAfter(.auto, nil, byReturn: false, .always),
                                        enterAfter(.userOnly, nil, byReturn: true, .always), enterAfter(.userAndPassword, nil, byReturn: true, .afterReturn),
                                        enterAfter(.auto, .signIn(userBox: true), byReturn: false, .never),
                                        enterAfter(.userAndPassword, .credentials, byReturn: false, .never)].joined(separator: " "),
           #""p" "p"+Enter "p" "p"+Enter "u" "u\tp"+Enter ".\\u\tp"+Enter "u\tp""#)
    // ⇧ while picking: the password waits for a click on the session's remote screen, never on the address bar.
    let readLines = [SessionProbe.Line(text: "https://portal.example.com/login", top: 0.10, height: 0.015),
                     SessionProbe.Line(text: "Sign in to Example Portal", top: 0.30, height: 0.02),
                     SessionProbe.Line(text: "Forgot your password? Visit help.example.com/reset for help", top: 0.60, height: 0.02)]
    let bar = OnePassword.addressBarBands(in: readLines)
    expect("address bar found", [0.105, 0.30, 0.60, 0.20].map { y in bar.contains { $0.contains(y) } ? "y" : "n" }.joined(), "ynnn")
    let frame = CGRect(x: 100, y: 100, width: 1000, height: 1000)
    func clickRule(_ y: Double, front: CGWindowID = 7, role: String? = "AXWindow") -> String {
        SessionClick.refusal(point: CGPoint(x: 500, y: 100 + y * 1000), under: (id: front, bounds: frame), windowID: 7, role: role, addressBar: bar)
            .map { $0.contains("address") ? "bar" : $0.contains("toolbar") ? "toolbar" : "outside" } ?? "ok"
    }
    expect("which clicks count", [clickRule(0.5), clickRule(0.105), clickRule(0.03, role: "AXToolbar"), clickRule(0.5, front: 9), clickRule(0.5, role: nil)].joined(separator: " "),
           "ok bar toolbar outside toolbar")
    expect("1Password accounts", OnePassword.accounts(from: Data(#"[{"url":"work.1password.com","email":"tech@example.com","user_uuid":"U","account_uuid":"A1"},{"email":"x"}]"#.utf8)).map { "\($0.id) \($0.address)" }.joined(separator: "|"), "A1 work.1password.com")
    expect("several accounts", [OnePassword.answered(status: 1, error: "found multiple accounts for filter"), OnePassword.classify("[ERROR] multiple accounts found. Use the --account flag").needsSetup].map { $0 ? "y" : "n" }.joined(), "yy")
    expect("the tool reaches 1Password", [OnePassword.answered(status: 0, error: ""), OnePassword.answered(status: 1, error: "[ERROR] account is not signed in"),
                                          OnePassword.answered(status: 1, error: "[ERROR] no account found for filter")].map { $0 ? "y" : "n" }.joined(), "yyn")
    expect("setup line", [OnePasswordSetup.summary(app: false, tool: false, worked: true), OnePasswordSetup.summary(app: true, tool: false, worked: true),
                          OnePasswordSetup.summary(app: true, tool: true, worked: true)].map { $0.hasPrefix("Not set up") ? "no" : "yes" }.joined(separator: " "), "no no yes")
    expect("local account", [WindowsPrompt.localAccount("LocalAdmin"), WindowsPrompt.localAccount("CORP\\jsmith"), WindowsPrompt.localAccount("a@b.com")].joined(separator: " "), ".\\LocalAdmin CORP\\jsmith a@b.com")
    expect("sign straight in", String(describing: WindowsPrompt.signIn(userBox: true).typing(username: "LocalAdmin", password: "pw")), String(describing: WindowsPrompt.Typing.text(".\\LocalAdmin\tpw\n")))
    expect("no user name, no typing", String(String(describing: WindowsPrompt.signIn(userBox: true).typing(username: "", password: "pw")).hasPrefix("refuse")), "true")
    // A panel row: Password, the login's details, Username, Username + Password unless the tech moves them.
    expect("row layout", PanelSlot.defaultOrder.map(\.title).joined(separator: " | "), "Password | Login info | Username | Username + Password")
    expect("move a button left", PanelSlot.moved(.username, by: -1, in: PanelSlot.defaultOrder).map(\.rawValue).joined(separator: " "), "password username info both")
    expect("cannot move past the end", PanelSlot.moved(.both, by: 1, in: PanelSlot.defaultOrder).map(\.rawValue).joined(separator: " "), "password info username both")
    expect("a stored layout missing some is completed", PanelSlot.complete([.both, .both]).map(\.rawValue).joined(separator: " "), "both password info username")
    // Return presses the row's first button, wherever the tech moved the buttons; the login's details are no button.
    expect("Return is the first button", [PanelSlot.defaultOrder, [.username, .password, .info, .both], [.info, .both, .password, .username], []]
        .map { PanelSlot.returnKind(in: $0).rawValue }.joined(separator: " "), "passwordOnly userOnly userAndPassword passwordOnly")
    // The box's buttons: what each one types, on a Windows screen and elsewhere.
    func typed(_ kind: PickKind, _ prompt: WindowsPrompt?) -> String {
        switch kind.text(username: "u", password: "p", prompt: prompt) { case .text(let t): return t.debugDescription; case .refuse: return "refused" }
    }
    expect("auto, other user", typed(.auto, .signIn(userBox: true)), #"".\\u\tp\n""#)
    expect("auto, web page", typed(.auto, nil), #""p""#)
    expect("user + password, web", typed(.userAndPassword, nil), #""u\tp""#)
    expect("user + password, admin prompt", typed(.userAndPassword, .adminPrompt(userBox: true)), #"".\\u\tp\n""#)
    expect("password into a user box refused", typed(.passwordOnly, .signIn(userBox: true)), "refused")
    expect("password, one user", typed(.passwordOnly, .signIn(userBox: false)), #""p\n""#)
    expect("user only, other user", typed(.userOnly, .signIn(userBox: true)), #"".\\u""#)
    expect("lock screen refuses any button", typed(.userAndPassword, .lockScreen), "refused")
    // Mac shortcuts over a Windows session (the U.S. layout's letter keys), and the key codes behind them.
    let cmdBit = SessionKeyRouter.command, optBit = SessionKeyRouter.option, shiftBit = SessionKeyRouter.shift
    func win(_ key: Int, _ mods: UInt64, commandV: Bool = true, switching: Bool = false) -> String {
        WindowsKeyMap.describe(WindowsKeyMap.translate(keyCode: UInt16(key), flags: mods, commandV: commandV, switching: switching),
                               names: [8: "C", 9: "V", 12: "Q", 6: "Z", 16: "Y", 1: "S", 7: "X"])
    }
    expect("⌘C", win(kVK_ANSI_C, cmdBit), "Ctrl+C")
    expect("⌘V types", win(kVK_ANSI_V, cmdBit), "type the clipboard")
    expect("⌘V without typing", win(kVK_ANSI_V, cmdBit, commandV: false), "Ctrl+V")
    expect("⇧⌘Z", win(kVK_ANSI_Z, cmdBit | shiftBit), "Ctrl+Y")
    expect("⇧⌘S", win(kVK_ANSI_S, cmdBit | shiftBit), "Ctrl+Shift+S")
    expect("⌘Tab", win(kVK_Tab, cmdBit), "Alt+Tab")
    expect("⇧⌘Tab", win(kVK_Tab, cmdBit | shiftBit), "Alt+Shift+Tab")
    expect("⌘Q", win(kVK_ANSI_Q, cmdBit), "Alt+F4")
    expect("⌘Space", win(kVK_Space, cmdBit), "Win+S")
    expect("⌘←", win(kVK_LeftArrow, cmdBit), "Home")
    expect("⇧⌘→", win(kVK_RightArrow, cmdBit | shiftBit), "Shift+End")
    expect("⌘↑", win(kVK_UpArrow, cmdBit), "Ctrl+Home")
    expect("⌥←", win(kVK_LeftArrow, optBit), "Ctrl+Left")
    expect("⌥⌫", win(kVK_Delete, optBit), "Ctrl+Backspace")
    expect("⌥X", win(kVK_ANSI_X, optBit), "Alt+X")
    let codes: [(UInt16, Int)] = [(WindowsKeyMap.tab, kVK_Tab), (WindowsKeyMap.space, kVK_Space), (WindowsKeyMap.delete, kVK_Delete),
        (WindowsKeyMap.forwardDelete, kVK_ForwardDelete), (WindowsKeyMap.left, kVK_LeftArrow), (WindowsKeyMap.right, kVK_RightArrow),
        (WindowsKeyMap.down, kVK_DownArrow), (WindowsKeyMap.up, kVK_UpArrow), (WindowsKeyMap.home, kVK_Home), (WindowsKeyMap.end, kVK_End),
        (WindowsKeyMap.f4, kVK_F4), (WindowsModifier.control.macKeyCode, kVK_Control), (WindowsModifier.alt.macKeyCode, kVK_Option),
        (WindowsModifier.shift.macKeyCode, kVK_Shift), (WindowsModifier.windows.macKeyCode, kVK_Command)]
    expect("key codes", String(codes.allSatisfy { Int($0.0) == $0.1 }), "true")
    expect("modifier key codes", WindowsKeyMap.modifierKeys.sorted().map(String.init).joined(separator: " "),
           [kVK_RightCommand, kVK_Command, kVK_Shift, kVK_Option, kVK_Control, kVK_RightShift, kVK_RightOption, kVK_RightControl].sorted().map(String.init).joined(separator: " "))
    // What a session's machine runs, read off its screen.
    func os(_ texts: [(String, Double)]) -> String { RemoteOS.classify(texts.map { line($0.0, $0.1) })?.rawValue ?? "nil" }
    expect("mac menu bar", os([("Finder File Edit View Go Window Help", 0.01)]), "mac")
    expect("mac lock screen", os([("Wednesday, December 17", 0.1), ("9:41", 0.15), ("LocalAdmin", 0.8), ("Enter Password", 0.85)]), "mac")
    expect("windows sign-in", os([("Other user", 0.5), ("User name", 0.55), ("Password", 0.6), ("Sign in to: CORP", 0.65)]), "windows")
    expect("windows taskbar clock", os([("3:40 PM", 0.95), ("12/17/2026", 0.97)]), "windows")
    expect("a lock screen alone says nothing", os([("3:40", 0.3), ("Wednesday, November 25", 0.35)]), "nil")
    expect("Microsoft's 'Enter password' is not a Mac", os([("Microsoft", 0.2), ("Enter password", 0.4), ("Forgot my password", 0.5)]), "nil")
    expect("a Windows console's menus are not a Mac", os([("File Action View Help", 0.03)]), "nil")
    expect("an Office ribbon is not a Mac", os([("File Home Insert Draw Design Layout View Help", 0.03)]), "nil")
    expect("a taskbar beats Mac-looking text", os([("Finder File Edit View Go Window Help", 0.01), ("12/17/2026", 0.97)]), "windows")
    expect("a Mac with Chrome in front", os([("Chrome File Edit View History Bookmarks Profiles Tab Window Help", 0.02), ("Thu Dec 17 1:11 PM", 0.02)]), "mac")
    expect("a Mac clock, day first", os([("Thu 17 Dec 13:11", 0.02)]), "mac")
    expect("a date low on the screen is no Mac clock", os([("Thu Dec 17 1:11 PM", 0.5)]), "nil")
    expect("⌘Tab switcher: Esc cancels", win(53, cmdBit, switching: true), "Alt+Esc")
    expect("⌘Tab switcher: ⇧Tab goes back", win(kVK_Tab, cmdBit | shiftBit, switching: true), "Alt+Shift+Tab")
    expect("⌘Esc outside the switcher", win(53, cmdBit), "Ctrl+Esc")
    expect("machine", PickMemory.machine(fromTitle: "ScreenConnect - LAB-ROOM12 - Connected") ?? "nil", "LAB-ROOM12")
    expect("machine while waiting", PickMemory.machine(fromTitle: "ScreenConnect - LAB-ROOM12 - Waiting for your guest...") ?? "nil", "LAB-ROOM12")
    expect("name start", [PickMemory.prefix(of: "LAB-ROOM12") ?? "nil", PickMemory.prefix(of: "DESKTOP-4F2K9") ?? "nil", PickMemory.prefix(of: "FRONTDESK") ?? "nil"].joined(separator: " "), "LAB nil nil")
    let picks = ["LAB-LOBBY": PickMemory.Pick(id: "lobby", at: 1), "LAB-GYM": PickMemory.Pick(id: "gym", at: 2), "ABC-1": PickMemory.Pick(id: "abc", at: 3)]
    expect("same machine", PickMemory.choose(from: picks, machine: "LAB-LOBBY")?.id ?? "nil", "lobby")
    expect("same name start, newest", PickMemory.choose(from: picks, machine: "LAB-ROOM12")?.id ?? "nil", "gym")
    expect("unrelated machine", PickMemory.choose(from: picks, machine: "XYZ-1")?.id ?? "nil", "nil")
    let lately = OnePassword.ranked(logins, session: "", hosts: [], recent: ["3", "2"])
    expect("recent picks first when nothing else says", lately.items.map(\.id).joined() + " \(lately.matched)", "321 false")
    let screenArea = NSRect(x: 0, y: 0, width: 3440, height: 1410)
    let sessionWindow = NSRect(x: 0, y: 264, width: 1924, height: 1146)
    let panelSize = PasswordPicker.panelSize(beside: sessionWindow, visible: screenArea, width: PasswordPicker.panelWidth)
    expect("panel as tall as the session window", "\(Int(panelSize.width))x\(Int(panelSize.height))", "\(Int(PasswordPicker.panelWidth))x1146")
    let shown = PasswordPicker.origin(beside: sessionWindow, size: panelSize, visible: screenArea)
    expect("panel right of the session, level with it", "\(Int(shown.x)) \(Int(shown.y))", "1930 264")
    let atRight = PasswordPicker.origin(beside: NSRect(x: 2800, y: 0, width: 640, height: 1000), size: panelSize, visible: screenArea)
    expect("no room on the right: left of it", "\(Int(atRight.x))", "\(2800 - Int(PasswordPicker.panelWidth) - 6)")
    let noRoom = PasswordPicker.origin(beside: screenArea, size: panelSize, visible: screenArea)
    expect("no room either side: just inside", "\(Int(noRoom.x))", "\(3440 - Int(PasswordPicker.panelWidth) - 8)")
    // A width saved on a big screen, opened on a laptop's (with the laptop left of the main screen).
    let laptop = NSRect(x: -1512, y: 0, width: 1512, height: 944)
    let tooWide = PasswordPicker.panelSize(beside: NSRect(x: -1400, y: 100, width: 900, height: 700), visible: laptop, width: 1800)
    expect("saved width wider than the screen: screen width", "\(Int(tooWide.width))", "1512")
    let onLaptop = PasswordPicker.origin(beside: NSRect(x: -1400, y: 100, width: 900, height: 700), size: tooWide, visible: laptop)
    expect("panel as wide as the screen starts at its left edge", "\(Int(onLaptop.x))", "-1512")
    let words = OnePassword.ranked([OnePassword.Item(id: "x", title: "accounts.example.com (billing@machinery.example)", username: "", vault: "V", urls: []),
                                    OnePassword.Item(id: "m", title: "Mac Studio", username: "", vault: "V", urls: []),
                                    OnePassword.Item(id: "b", title: "MacBook Pro", username: "", vault: "V", urls: [])],
                                   session: "ScreenConnect - LAB-MAC-STUDIO - Connected")
    expect("whole words: mac is not machinery", words.items.map(\.id).joined() + " \(words.matched)", "mxb true")
    let remembered = OnePassword.ranked(logins, session: "", hosts: [], preferred: "2")
    expect("remembered first", "\(remembered.items.first?.id ?? "-") \(remembered.matched) \(remembered.usedPreferred)", "2 true true")
    let rememberedButPage = OnePassword.ranked(logins, session: "", hosts: ["qsys.com"], preferred: "2")
    expect("a page's address beats memory", "\(rememberedButPage.items.first?.id ?? "-") \(rememberedButPage.usedPreferred)", "1 false")
    expect("address in a query", OnePassword.host(of: "accounts.example.com/signin?continue=https://mail.example.com/") ?? "nil", "accounts.example.com")
    let noSite = OnePassword.ranked(logins, session: "ScreenConnect - Front Desk - Connected", hosts: ["nothing.example.org"])
    expect("no site: session name", "\(noSite.items.first?.id ?? "-") \(noSite.matched) \(noSite.host ?? "-") \(noSite.read ?? "-")", "2 true - nothing.example.org")
    print("multi ping checks: \(failures.isEmpty ? "all passed" : "\(failures.count) failed")")
    exit(map == nil || !failures.isEmpty ? 1 : 0)
}

// `--probe-test`: list the ScreenConnect session windows and read the first one off the screen (nothing is typed).
if CommandLine.arguments.contains("--probe-test") {
    diagnosticRun()
    let sessions = SessionWindows.all()
    print("sessions: \(sessions.count)")
    for s in sessions { print("  pid \(s.pid) window \(s.windowID) \(Int(s.bounds.width))x\(Int(s.bounds.height)) title=\(s.title) name=\(s.name)") }
    let i = CommandLine.arguments.firstIndex(of: "--probe-test")!
    let wanted = CommandLine.arguments.count > i + 1 ? CGWindowID(CommandLine.arguments[i + 1]) : nil
    let keep = CommandLine.arguments.count > i + 2 ? CommandLine.arguments[i + 2] : nil
    if let windowID = wanted ?? sessions.first?.windowID {
        // Off the main thread: the main thread is parked on the semaphore and must not be needed.
        let sema = DispatchSemaphore(value: 0)
        Task.detached {
            let started = Date()
            let text = await SessionProbe.screenText(windowID: windowID, keepCaptureAt: keep)
            print("window \(windowID): text in \(Int(Date().timeIntervalSince(started) * 1000)) ms: \(text == nil ? "FAILED (Screen Recording?)" : "\(text!.count) characters")")
            for line in (text ?? "").components(separatedBy: .newlines) where line.rangeOfCharacter(from: .decimalDigits) != nil { print("  | \(line)") }
            if let r = SessionProbe.parse(text ?? "") { print("  marker line found: \(r)") }
            sema.signal()
        }
        if sema.wait(timeout: .now() + 60) == .timedOut { print("timed out") }
    }
    exit(0)
}

// `--dump-chat`: wake ChatGPT the way auto-send does (never activating it) and show what auto-send reads in each
// chat app's front window: the message box (its length, never its text) and the composer's buttons.
if CommandLine.arguments.contains("--dump-chat") {
    diagnosticRun()
    let ids = ["anthropic", "openai", "chatgpt", "codex", "grok", "xai", ".x.grok"]
    let apps = NSWorkspace.shared.runningApplications.filter { app in
        let b = (app.bundleIdentifier ?? "").lowercased()
        return ids.contains { b.contains($0) } && app.activationPolicy == .regular
    }
    // Chat websites open in a browser (grok.com): each such window's message box.
    for window in WindowHitTest.onScreenWindows() {
        guard let app = NSRunningApplication(processIdentifier: window.ownerPID), PasteTarget.isBrowser(app),
              let target = PasteTarget.matching(app, window: window, in: Set(PasteTarget.allCases)) else { continue }
        let url = ChatSend.pageURL(pid: app.processIdentifier, windowID: window.windowID)
        let woke = PasteTarget.showsPageOnlyWhenAsked(app) && !ChatSend.isAwake(pid: app.processIdentifier)
        if woke {
            ChatSend.wakeAccessibility(pid: app.processIdentifier, takeOver: false)
            Thread.sleep(forTimeInterval: 0.3)
        }
        var state = Composer(pid: app.processIdentifier, windowID: window.windowID).read()
        for _ in 0..<8 where woke && state.text == nil {
            Thread.sleep(forTimeInterval: 0.25)
            state = Composer(pid: app.processIdentifier, windowID: window.windowID).read()
        }
        if woke { ChatSend.releaseAccessibility(pid: app.processIdentifier, wait: true) }
        print("== \(target.title) website in \(app.localizedName ?? "?") window \(window.windowID): host=\(url?.host ?? "unknown") box=\(state.text == nil ? "unreadable" : "\(state.text!.count) chars, typed \(state.typed?.count ?? 0)") streaming=\(state.streaming) send=\(state.sendEnabled.map { $0 ? "enabled" : "disabled" } ?? "none")")
        print("   composer buttons: \(state.buttons.joined(separator: ", "))")
    }
    print("chat apps: \(apps.count); AXIsProcessTrusted=\(AXIsProcessTrusted()); front=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
    for app in apps {
        let pid = app.processIdentifier
        print("== \(app.localizedName ?? "?") [\(app.bundleIdentifier ?? "?")] awake=\(ChatSend.isAwake(pid: pid))")
        if PasteTarget.allCases.contains(where: { $0.needsAccessibilityWake && $0.matches(app) }) {
            ChatSend.wakeAccessibility(pid: pid, takeOver: false)
            for i in 1...8 where !ChatSend.isAwake(pid: pid) {
                Thread.sleep(forTimeInterval: 0.5)
                print("   t+\(Double(i) * 0.5)s awake=\(ChatSend.isAwake(pid: pid)) front=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
            }
        }
        guard let window = WindowHitTest.frontWindow(ofPID: pid) else { print("   no window on screen"); continue }
        let state = Composer(pid: pid, windowID: window.windowID).read()
        if PasteTarget.isBrowser(app) { continue }
        print("   window \(window.windowID): box=\(state.text == nil ? "unreadable" : "\(state.text!.count) chars, typed \(state.typed?.count ?? 0)") streaming=\(state.streaming) send=\(state.sendEnabled.map { $0 ? "enabled" : "disabled" } ?? "none")")
        print("   composer buttons: \(state.buttons.joined(separator: ", "))")
    }
    ChatSend.releaseAccessibility(wait: true)   // switched back off if this run switched it on
    exit(0)
}

/// ChatGPT (the app auto-send pastes into), its front window, and its message box once its tree is awake (up to
/// `wait` seconds). For the diagnostics below; never brings ChatGPT forward.
func chatGPTBox(wait: TimeInterval) -> (app: NSRunningApplication, window: CGWindowID, composer: Composer, state: ComposerState)? {
    guard let app = NSWorkspace.shared.runningApplications.first(where: { PasteTarget.chatGPT.matches($0) }) else { return nil }
    guard let window = WindowHitTest.frontWindow(ofPID: app.processIdentifier) else { return nil }
    ChatSend.wakeAccessibility(pid: app.processIdentifier, takeOver: false)
    let composer = Composer(pid: app.processIdentifier, windowID: window.windowID)
    var state = composer.read()
    let deadline = Date().addingTimeInterval(wait)
    while state.text == nil, Date() < deadline {
        Thread.sleep(forTimeInterval: 0.25)
        state = composer.read()
    }
    return (app, window.windowID, composer, state)
}

func describe(_ s: ComposerState) -> String {
    "box=\(s.text == nil ? "unreadable" : "\(s.typed?.count ?? 0) chars typed") streaming=\(s.streaming) send=\(s.sendEnabled.map { $0 ? "enabled" : "disabled" } ?? "none") pictures=\(s.images) extras=\(s.extras) buttons=[\(s.buttons.joined(separator: ", "))]"
}

/// The CGWindowID behind an accessibility window (for the probe below).
@_silgen_name("_AXUIElementGetWindow")
private func probeWindowID(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

// `--ax-probe BUNDLE_ID`: what accessibility shows of an app (its windows, the two "expose yourself" switches, and the
// roles in its front window), before and after asking it to show everything. For working out a chat app that cannot
// be read. Prints roles, labels and sizes only, never text.
if let i = CommandLine.arguments.firstIndex(of: "--ax-probe"), CommandLine.arguments.count > i + 1 {
    diagnosticRun()
    let bid = CommandLine.arguments[i + 1]
    func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bid }) else { print("probe: \(bid) not running"); exit(2) }
    let el = AXUIElementCreateApplication(app.processIdentifier)
    func show(_ when: String) {
        let windows = attr(el, kAXWindowsAttribute) as? [AXUIElement] ?? []
        print("probe \(when): pid=\(app.processIdentifier) enhanced=\(String(describing: attr(el, "AXEnhancedUserInterface"))) manual=\(String(describing: attr(el, "AXManualAccessibility"))) windows=\(windows.count)")
        for w in windows {
            var id: CGWindowID = 0
            _ = probeWindowID(w, &id)
            var counts: [String: Int] = [:]
            var labels: [String] = []
            var queue = [w]; var seen = 0
            while !queue.isEmpty, seen < 20000 {
                let e = queue.removeFirst(); seen += 1
                let role = attr(e, kAXRoleAttribute) as? String ?? "?"
                counts[role, default: 0] += 1
                if role == "AXButton", labels.count < 40 {
                    let l = (attr(e, kAXDescriptionAttribute) as? String) ?? (attr(e, kAXTitleAttribute) as? String) ?? ""
                    if !l.isEmpty { labels.append(l) }
                }
                if role == "AXTextArea" || role == "AXTextField" {
                    let focused = (attr(e, kAXFocusedAttribute) as? Bool) == true
                    let len = (attr(e, kAXValueAttribute) as? String)?.count ?? -1
                    print("   text element: \(role) focused=\(focused) valueLength=\(len) desc=\((attr(e, kAXDescriptionAttribute) as? String) ?? "")")
                }
                if let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] { queue.append(contentsOf: kids) }
            }
            let top = counts.sorted { $0.value > $1.value }.prefix(12).map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            print("  window \(id) title?=\((attr(w, kAXTitleAttribute) as? String)?.isEmpty == false) elements=\(seen): \(top)")
            print("   buttons: \(labels.joined(separator: " | "))")
        }
    }
    show("before")
    let manual = AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    let enhanced = AXUIElementSetAttributeValue(el, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    print("probe: set manual=\(manual.rawValue) enhanced=\(enhanced.rawValue)")
    func size() -> Int {
        guard let w = (attr(el, kAXWindowsAttribute) as? [AXUIElement])?.first else { return 0 }
        var queue = [w]; var seen = 0
        while !queue.isEmpty, seen < 400 {
            let e = queue.removeFirst(); seen += 1
            if let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] { queue.append(contentsOf: kids) }
        }
        return seen
    }
    for t in 1...20 {
        Thread.sleep(forTimeInterval: 0.5)
        let focused = attr(el, kAXFocusedUIElementAttribute).map { attr($0 as! AXUIElement, kAXRoleAttribute) as? String ?? "?" } ?? "none"
        print("  t+\(Double(t) / 2)s: elements=\(size()) focused=\(focused) manual=\(String(describing: attr(el, "AXManualAccessibility")))")
        if size() > 60 { break }
    }
    show("after")
    AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanFalse)
    AXUIElementSetAttributeValue(el, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
    exit(0)
}

// `--ocr-bottom WINDOW_ID [FRACTION]`: the text in the bottom part of a window (default the lowest quarter), with where
// each line sits (x, y from the bottom, width, as fractions of the window). For working out a chat app's message box
// when accessibility cannot see it. Only that strip is read.
if let i = CommandLine.arguments.firstIndex(of: "--ocr-bottom"), CommandLine.arguments.count > i + 1, let wid = UInt32(CommandLine.arguments[i + 1]) {
    let fraction = CommandLine.arguments.count > i + 2 ? Double(CommandLine.arguments[i + 2]) ?? 0.25 : 0.25
    let path = NSTemporaryDirectory() + "speedybot-ocr-\(getpid()).png"
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    task.arguments = ["-x", "-o", "-l", String(wid), path]
    try? task.run(); task.waitUntilExit()
    defer { try? FileManager.default.removeItem(atPath: path) }
    guard let image = NSImage(contentsOfFile: path), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { print("ocr: capture failed"); exit(1) }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.regionOfInterest = CGRect(x: 0, y: 0, width: 1, height: fraction)
    try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
    print("ocr: window \(wid) \(cg.width)x\(cg.height), bottom \(Int(fraction * 100))%")
    for r in request.results ?? [] {
        guard let text = r.topCandidates(1).first?.string else { continue }
        // Bounding boxes come back in the region's own coordinates: back to the whole window.
        let b = r.boundingBox
        print(String(format: "  x=%.2f y=%.3f w=%.2f  %@", b.minX, b.minY * fraction, b.width, text))
    }
    exit(0)
}

// `--browser-probe`: the browser windows on screen, whether their title mentions Grok, and the host each one's page is
// from (read through accessibility). Only titles that mention Grok are printed. For telling a grok.com tab apart.
if CommandLine.arguments.contains("--browser-probe") {
    diagnosticRun()
    func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    let browsers = ["com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser", "com.brave.Browser", "com.microsoft.edgemac"]
    let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for app in NSWorkspace.shared.runningApplications where browsers.contains(app.bundleIdentifier ?? "") {
        let pid = app.processIdentifier
        print("== \(app.localizedName ?? "?") [\(app.bundleIdentifier ?? "")] pid \(pid)")
        for d in raw where (d[kCGWindowOwnerPID as String] as? pid_t) == pid && (d[kCGWindowLayer as String] as? Int) == 0 {
            let title = d[kCGWindowName as String] as? String ?? ""
            let id = d[kCGWindowNumber as String] as? CGWindowID ?? 0
            print("  window \(id): title \(title.isEmpty ? "(none)" : title.localizedCaseInsensitiveContains("grok") ? "\"\(title)\"" : "(no Grok)")")
        }
        // The page each window shows: the web area's URL, host only.
        let el = AXUIElementCreateApplication(pid)
        for w in attr(el, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
            var queue = [w]; var seen = 0; var hosts: [String] = []
            while !queue.isEmpty, seen < 3000 {
                let e = queue.removeFirst(); seen += 1
                if (attr(e, kAXRoleAttribute) as? String) == "AXWebArea" {
                    if let url = attr(e, "AXURL") as? URL { hosts.append(url.host ?? "?") } else { hosts.append("(no URL)") }
                    continue
                }
                if let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] { queue.append(contentsOf: kids) }
            }
            let doc = (attr(w, "AXDocument") as? String).flatMap { URL(string: $0)?.host } ?? "-"
            print("  ax window: AXDocument host=\(doc) web areas=\(hosts) elements=\(seen)")
        }
    }
    exit(0)
}

// `--set-1password-account ID`: the 1Password account Speedy Bot uses when the Mac has several (an id from
// `op account list`). For scripts/setup-1password.sh; prints what it did and exits.
if let i = CommandLine.arguments.firstIndex(of: "--set-1password-account") {
    let id = CommandLine.arguments.count > i + 1 ? CommandLine.arguments[i + 1] : ""
    guard (1...64).contains(id.count), id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
        print("usage: --set-1password-account ACCOUNT_ID   (the account_uuid from: op account list --format json)")
        exit(2)
    }
    OnePassword.chosenAccount = id
    print("Speedy Bot will use 1Password account \(id)")
    exit(0)
}

// `--check-1password`: can `op` reach the 1Password app when Speedy Bot starts it? Start this copy through
// LaunchServices (open -n -a "Speedy Bot" --args --check-1password) so macOS counts it as Speedy Bot, as it does the
// running app; the answer is printed and logged ("check-1password:").
if CommandLine.arguments.contains("--check-1password") {
    diagnosticRun()
    var report = OnePassword.connectionReport()
    // Which site the Password key would match: the remote browser in each ScreenConnect session window (read off the
    // screen), and the page in each browser on this Mac (and whether it is a .fm site, where it types here).
    let done = DispatchSemaphore(value: 0)
    final class Lines: @unchecked Sendable { var all: [String] = [] }
    let found = Lines()
    let sessions = NSWorkspace.shared.runningApplications.filter { FrontmostAppGate.isScreenConnect($0) }.compactMap { WindowHitTest.frontWindow(ofPID: $0.processIdentifier) }
    let browsers = NSWorkspace.shared.runningApplications.filter { PasteTarget.isBrowser($0) }.map { ($0.processIdentifier, $0.localizedName ?? "browser") }
    Task.detached {
        for w in sessions {
            let started = Date()
            let lines = await SessionProbe.screenLines(windowID: w.windowID) ?? []
            let hosts = OnePassword.pageHosts(in: lines)
            let windows = WindowsPrompt.showing(in: lines).map { "Windows: \($0.note)" } ?? (hosts.isEmpty ? "no site or Windows sign-in read" : hosts.joined(separator: ", "))
            let remembered = PickMemory.machine(fromTitle: w.title).flatMap(PickMemory.recall(machine:)).map { "; remembered: \($0.note)" } ?? ""
            let reads = RemoteOS.classify(lines).map { "reads as \($0.name)" } ?? "OS not recognised"
            found.all.append("session \"\(w.title)\": \(windows); \(reads)\(remembered) (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
        }
        for (pid, name) in browsers {
            let started = Date()
            let page = await OnePassword.browserPage(pid: pid)
            let host = page.host ?? "no address read"
            let local = page.host.map { OnePassword.typesLocally(onHost: $0) ? "types here (.fm)" : "not .fm" } ?? ""
            found.all.append("\(name): \(host) \(local)\(page.inBrowserField ? ", keyboard in the browser's own field" : "") (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
        }
        done.signal()
    }
    done.wait()
    report += found.all
    for line in report {
        print("check-1password: \(line)")
        SpeedyShared.log.notice("check-1password: \(line, privacy: .public)")
    }
    exit(0)
}

// `--preview-password-panel PATH`: shows the 1Password panel with made-up logins beside a stand-in window for a
// moment and saves a picture of it to PATH (checking its look without a session or the vault).
if let i = CommandLine.arguments.firstIndex(of: "--preview-password-panel"), CommandLine.arguments.count > i + 1 {
    let path = CommandLine.arguments[i + 1]
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    let picker = PasswordPicker()
    let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1600, height: 1000)
    let stand = NSRect(x: screen.minX + 420, y: screen.minY + 80, width: 900, height: 600)
    let number = picker.previewForCheck(over: stand)
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    let shot = Process()
    shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    shot.arguments = ["-x", "-o", "-l", String(number), path]
    try? shot.run()
    shot.waitUntilExit()
    picker.close()
    print("preview: window \(number) -> \(path) (\(shot.terminationStatus == 0 ? "saved" : "failed"))")
    exit(shot.terminationStatus == 0 ? 0 : 1)
}

// `--check-chat`: would auto-send send into ChatGPT's message box as it is right now? The same rule auto-send uses
// (ScreenshotPasteController.sendBlocker), so a change in how ChatGPT draws its box shows up here, at install,
// instead of as screenshots that quietly stop sending. Exit 0: would send; 1: would not; 2: no ChatGPT to look at.
if CommandLine.arguments.contains("--check-chat") {
    diagnosticRun()
    guard let chat = chatGPTBox(wait: 4) else {
        print("check-chat: ChatGPT is not open (or has no window on this desktop); nothing to check")
        ChatSend.releaseAccessibility(wait: true)
        exit(2)
    }
    print("check-chat: \(describe(chat.state))")
    let blocker = ScreenshotPasteController.sendBlocker(chat.state, ours: nil)
    ChatSend.releaseAccessibility(wait: true)
    if let blocker {
        print(blocker == "unreadable"
              ? "check-chat: WOULD NOT SEND: the message box could not be read"
              : "check-chat: WOULD NOT SEND: the box reads as holding something (empty it in ChatGPT and check again; if it IS empty, ChatGPT has changed and auto-send needs a fix)")
        exit(1)
    }
    print("check-chat: OK, auto-send would send into this box")
    exit(0)
}

// `--test-background-paste`: try putting a test picture into ChatGPT's message box WITHOUT bringing ChatGPT forward:
// first its own Edit > Paste menu item through accessibility, then Cmd+V posted to its process. Reports what the box
// shows after each and whether ChatGPT came forward; removes the test picture again and puts the clipboard back.
if CommandLine.arguments.contains("--test-background-paste") {
    diagnosticRun()
    func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    func title(_ e: AXUIElement) -> String { (attr(e, kAXTitleAttribute) as? String) ?? "" }
    func front() -> String { NSWorkspace.shared.frontmostApplication?.localizedName ?? "?" }
    guard let chat = chatGPTBox(wait: 4), chat.state.text != nil else {
        print("bg-paste: ChatGPT's message box could not be read (is ChatGPT open with a window on this desktop?)")
        ChatSend.releaseAccessibility(wait: true)
        exit(2)
    }
    let pid = chat.app.processIdentifier
    if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
        print("bg-paste: ChatGPT is the app in front; click another app first so the test means something")
        ChatSend.releaseAccessibility(wait: true)
        exit(2)
    }
    print("bg-paste: front app = \(front()); before: \(describe(chat.state))")
    // A small test picture.
    let image = NSImage(size: NSSize(width: 240, height: 90))
    image.lockFocus()
    NSColor.systemYellow.setFill(); NSRect(x: 0, y: 0, width: 240, height: 90).fill()
    ("Speedy Bot test" as NSString).draw(at: NSPoint(x: 20, y: 35), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 22)])
    image.unlockFocus()
    guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { exit(3) }
    let saved = ClipboardSwap.snapshot()
    // A second, private type on the item: the running Speedy Bot does not take this for a screenshot (and send it).
    NSPasteboard.general.clearContents()
    let item = NSPasteboardItem()
    item.setData(png, forType: .png)
    item.setString("test", forType: NSPasteboard.PasteboardType("net.fm.speedybot.test"))
    NSPasteboard.general.writeObjects([item])
    func changed(_ s: ComposerState) -> Bool {
        s.extras > chat.state.extras || s.images > chat.state.images || (s.sendButton != nil && chat.state.sendButton == nil)
    }
    func settle() -> ComposerState {
        var s = chat.composer.read()
        for _ in 0..<8 where !changed(s) { Thread.sleep(forTimeInterval: 0.25); s = chat.composer.read() }
        return s
    }
    var worked: String?
    // A: Edit > Paste through accessibility.
    let appEl = AXUIElementCreateApplication(pid)
    var pasteItem: AXUIElement?
    if let bar = attr(appEl, kAXMenuBarAttribute).map({ $0 as! AXUIElement }),
       let items = attr(bar, kAXChildrenAttribute) as? [AXUIElement],
       let edit = items.first(where: { title($0) == "Edit" }),
       let menu = (attr(edit, kAXChildrenAttribute) as? [AXUIElement])?.first,
       let paste = (attr(menu, kAXChildrenAttribute) as? [AXUIElement])?.first(where: { title($0) == "Paste" }) {
        pasteItem = paste
        let err = AXUIElementPerformAction(paste, kAXPressAction as CFString)
        let after = settle()
        print("bg-paste A (Edit > Paste menu item): press=\(err.rawValue) front app now = \(front()); after: \(describe(after))")
        if changed(after) { worked = "A" }
    } else {
        print("bg-paste A: could not find ChatGPT's Edit > Paste menu item")
    }
    // C: its window made main and its box focused through accessibility (no activation), then Edit > Paste.
    if worked == nil, let paste = pasteItem {
        let r = chat.composer.focusQuietly()
        Thread.sleep(forTimeInterval: 0.3)
        let err = AXUIElementPerformAction(paste, kAXPressAction as CFString)
        let after = settle()
        print("bg-paste C (window main + box focused, then Edit > Paste): main=\(r.main.rawValue) focus=\(r.focus.rawValue) press=\(err.rawValue) front app now = \(front()); after: \(describe(after))")
        if changed(after) { worked = "C" }
    }
    // B: Cmd+V posted to ChatGPT's process only (after C has focused its box).
    if worked == nil {
        let src = CGEventSource(stateID: .privateState)
        let v = LayoutKeyMap.keyCodeWithCommand(for: "v") ?? 9
        let down = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: false)
        down?.flags = .maskCommand; up?.flags = .maskCommand
        down?.postToPid(pid); up?.postToPid(pid)
        let after = settle()
        print("bg-paste B (Cmd+V posted to ChatGPT's process): front app now = \(front()); after: \(describe(after))")
        if changed(after) { worked = "B" }
    }
    // Clean up: take the test picture out again, and give the clipboard back.
    Thread.sleep(forTimeInterval: 1.0)
    if worked != nil {
        let now = chat.composer.read()
        print("bg-paste: test picture in the box; its remove button: \(now.buttons.filter { $0.hasPrefix("remove") })")
    }
    if let saved { ClipboardSwap.restore(saved) }
    ChatSend.releaseAccessibility(wait: true)
    print(worked.map { "bg-paste: RESULT: method \($0) put the picture in with ChatGPT in the background" } ?? "bg-paste: RESULT: neither method pasted with ChatGPT in the background")
    exit(worked == nil ? 1 : 0)
}

// `--check-session-keys [front] [keep]`: with a ScreenConnect session in front, watch ⌘Space and ⌘Tab for a minute
// and say what became of each press. Nothing is typed for you: the keys you press are the test, and the remote
// screen shows whether they arrived. `front` hands them over the other way (KeyEventTap.Delivery), in case the
// first does nothing on the remote; `keep` makes Speedy Bot itself use the way this run used from now on.
if let at = CommandLine.arguments.firstIndex(of: "--check-session-keys") {
    diagnosticRun()
    let words = CommandLine.arguments.dropFirst(at + 1)
    let delivery: KeyEventTap.Delivery = words.contains("front") ? .frontApp : .process
    let way = delivery == .process ? "posted to the session app's process" : "put back for the app that has the keyboard"
    func idle(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    print("session-keys: Accessibility \(Permissions.accessibilityTrusted ? "allowed" : "NOT allowed"); may post keys: \(Permissions.canPostEvents ? "yes" : "no"); Secure Input: \(Permissions.secureInputActive ? "ON (a password field has the keyboard, and macOS hides key presses meanwhile)" : "off")")
    guard Permissions.accessibilityTrusted || Permissions.canPostEvents else {
        print("session-keys: the app this is run from (Terminal, say) has to be allowed under System Settings > Privacy & Security > Accessibility")
        exit(2)
    }
    // Speedy Bot itself leaves the shortcuts to this check until it ends (or, if it is stopped, a few seconds later).
    DistributedNotificationCenter.default().postNotificationName(SessionShortcutsController.checkNotice, object: "running", userInfo: nil, deliverImmediately: true)
    let beat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
        DistributedNotificationCenter.default().postNotificationName(SessionShortcutsController.checkNotice, object: "running", userInfo: nil, deliverImmediately: true)
    }
    atexit {
        DistributedNotificationCenter.default().postNotificationName(SessionShortcutsController.checkNotice, object: "done", userInfo: nil, deliverImmediately: true)
    }
    if SpeedyShared.bool(SpeedyShared.sessionShortcutsKey, default: false) {
        print("session-keys: Speedy Bot's own switch for this is on; Speedy Bot leaves these shortcuts to this check until it ends")
        idle(0.5)
    }
    print("session-keys: bring a ScreenConnect session to the front (waiting up to a minute)")
    var inFront: NSRunningApplication?
    for _ in 0..<240 where inFront == nil {
        if let front = NSWorkspace.shared.frontmostApplication, SessionPointer.isSessionApp(front) { inFront = front } else { idle(0.25) }
    }
    guard let session = inFront else {
        print("session-keys: no ScreenConnect session came to the front")
        exit(2)
    }
    let pid = session.processIdentifier
    for w in SessionPointer.windowsOnScreen() where w.pid == pid {
        print("session-keys: its window \(w.id): layer \(w.layer), \(Int(w.bounds.width)) x \(Int(w.bounds.height)) at \(Int(w.bounds.minX)),\(Int(w.bounds.minY)), \(w.title.isEmpty ? "no title" : "\"\(w.title)\"")")
    }
    let now = SessionPointer.look(client: pid)
    print("session-keys: the pointer is \(now.place.rawValue) (\(now.detail))")
    // @Sendable: the key taps call this from their own thread.
    @Sendable func name(_ keyCode: UInt16) -> String {
        keyCode == SystemShortcut.spotlight.keyCode ? "Space" : keyCode == SystemShortcut.appSwitcher.keyCode ? "Tab" : "key \(keyCode)"
    }
    let tap = KeyEventTap(client: pid, shortcuts: [.spotlight, .appSwitcher], guarded: SessionShortcutsController.guardedKeys(), delivery: delivery,
                          decide: { client, keyCode in
                              let found = SessionPointer.look(client: client)
                              print("session-keys: ⌘\(name(keyCode)) pressed with the pointer \(found.place.rawValue) (\(found.detail)): \(found.place == .session ? "this hold of ⌘ goes to the session" : "left to this Mac")")
                              return found.place == .session
                          },
                          report: { why in print("session-keys: macOS switched the key taps off (\(why == .tooSlow ? "an answer took too long" : "it wanted the keyboard")); the check ends here") },
                          trace: { keyCode, down, verdict in
                              let what = verdict == .redirect ? "sent to the session"
                                  : name(keyCode).hasPrefix("key") ? "held back (it would quit or hide the session app on this Mac)"
                                  : !down ? "dropped, like its press"
                                  : "dropped (a key held down counts once on the remote, or the press came too late)"
                              print("session-keys:   \(name(keyCode)) \(down ? "press" : "release") \(what)")
                          },
                          kept: { why in
                              print("session-keys: this hold of ⌘ is left to this Mac without asking where the pointer is: \(why.rawValue)")
                          })
    guard let placement = tap.start() else {
        print("session-keys: macOS refused the key taps (the Accessibility permission, see above)")
        exit(1)
    }
    print("session-keys: watching \(placement.rawValue); keys for the session are \(way)")
    print("session-keys: for the next 60 seconds, press ⌘Space and ⌘Tab with the pointer over the session, then with it somewhere else")
    for _ in 0..<60 {
        idle(1)
        if !tap.check() { print("session-keys: macOS is not showing this check the ⌘ key (Secure Input, or the permission)") }
    }
    tap.stop()
    beat.invalidate()
    if let unit = tap.lastStampUnit {
        print("session-keys: the key events here were stamped in \(unit == .ticks ? "the clock's ticks (the keyboard's own way)" : "nanoseconds")")
    }
    if words.contains("keep") {
        SpeedyShared.defaults.set(delivery.rawValue, forKey: SpeedyShared.sessionKeyDeliveryKey)
        print("session-keys: Speedy Bot itself now hands these keys over this way (\(way)), from the next time a session comes to the front")
    } else if delivery == .process {
        print("session-keys: done. If the remote did nothing with the presses reported as sent, try the other way of handing them over: run this again with the word front after it")
    } else {
        print("session-keys: done. If this way worked and the first did not, run this once more with the words front keep after it, and Speedy Bot itself will use it")
    }
    exit(0)
}

// `--restore-screenshot-settings`: put the screenshot settings back without starting the app (used by uninstall).
if CommandLine.arguments.contains("--restore-screenshot-settings") {
    ScreencapturePrefs.restore()
    exit(0)
}

// `--snapshot-setup <file.png>`: the same for the first-run setup window.
if let i = CommandLine.arguments.firstIndex(of: "--snapshot-setup"), CommandLine.arguments.count > i + 1 {
    diagnosticRun()
    let host = NSHostingView(rootView: SetupView(state: AppState(), status: SetupStatus(), onDone: {}).background(Color(nsColor: .windowBackgroundColor)))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    var ok = false
    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
        host.cacheDisplay(in: host.bounds, to: rep)
        ok = (try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))) != nil
    }
    exit(ok ? 0 : 1)
}

// `--snapshot-1password <file.png> [new|setting|accounts|failed|ready]`: the same for the 1Password setup steps, with made-up answers.
if let i = CommandLine.arguments.firstIndex(of: "--snapshot-1password"), CommandLine.arguments.count > i + 1 {
    diagnosticRun()
    let stage = CommandLine.arguments.count > i + 2 ? CommandLine.arguments[i + 2] : "new"
    let setup: OnePasswordSetup
    switch stage {
    case "setting": setup = OnePasswordSetup(appInstalled: true, toolInstalled: true, link: .off, test: .idle)
    case "failed": setup = OnePasswordSetup(appInstalled: true, toolInstalled: true, link: .off, test: .failed(OnePassword.Failure.integrationOff("").message))
    case "accounts": setup = OnePasswordSetup(appInstalled: true, toolInstalled: true, link: .on, test: .idle, accounts: [
        OnePassword.Account(id: "a", email: "tech@example.com", address: "work.1password.com"), OnePassword.Account(id: "b", email: "me@example.net", address: "my.1password.com")])
    case "ready": setup = OnePasswordSetup(appInstalled: true, toolInstalled: true, link: .on, test: .connected(128))
    default: setup = OnePasswordSetup(appInstalled: true, toolInstalled: false, link: .unknown, test: .idle)
    }
    let host = NSHostingView(rootView: OnePasswordSetupView(setup: setup, shortcut: { HotKeySpec.defaultPasswordLabel }, homebrew: true, onDone: {})
        .background(Color(nsColor: .windowBackgroundColor)))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    var ok = false
    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
        host.cacheDisplay(in: host.bounds, to: rep)
        ok = (try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))) != nil
    }
    exit(ok ? 0 : 1)
}

// `--snapshot <file.png>` / `--snapshot-ping <file.png>`: draw a page of the window to a picture without showing
// it (for the README and checks).
for (flag, page) in [("--snapshot", MainPage.switches), ("--snapshot-ping", MainPage.multiPing)] {
    if let i = CommandLine.arguments.firstIndex(of: flag), CommandLine.arguments.count > i + 1 {
        _ = NSApplication.shared
        // An optional height after the path draws more of a long page (for checks).
        let height = CommandLine.arguments.count > i + 2 ? Double(CommandLine.arguments[i + 2]).map { CGFloat($0) } : nil
        exit(MainWindowController.snapshot(state: AppState(), page: page, to: URL(fileURLWithPath: CommandLine.arguments[i + 1]), height: height) ? 0 : 1)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)   // a normal app: Dock icon, its own menus, Cmd+Tab

// A polite kill (an installer, a logout script, `kill`) must quit the same way Quit does, because quitting is
// what puts the tech's screenshot settings back.
let quitSignals: [DispatchSourceSignal] = [SIGTERM, SIGINT, SIGHUP].map { sig in
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { MainActor.assumeIsolated { NSApp.terminate(nil) } }
    source.resume()
    return source
}

app.run()
