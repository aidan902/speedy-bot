// Temporary check, not part of the app. Runs the app's own key-tap code for ⌘Space / ⌘Tab on a real Mac and
// presses the keys the way a keyboard would.
//
// Three copies of this program take part:
//   receiver  a window called like a ScreenConnect session window, which writes down every key event it gets
//             (started from a copy of the program named "ScreenConnect-stand-in", so the app's own test for
//             "is this the ScreenConnect client" says yes). A Java window can stand in as well (Receiver.java).
//   taps      the app's real code: SessionShortcutsController as the app runs it, or a bare KeyEventTap with
//             the app's real pointer test as its question.
//   driver    presses the keys, moves the pointer, and says what this Mac and the receiver did.
import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
@testable import SpeedyParts

setvbuf(stdout, nil, _IOLBF, 0)

let marker: Int64 = KeyEventTap.marker
let tabKey: CGKeyCode = 48, spaceKey: CGKeyCode = 49, commandKey: CGKeyCode = 55, shiftKey: CGKeyCode = 56
let escapeKey: CGKeyCode = 53, qKey: CGKeyCode = 12, kKey: CGKeyCode = 40, fourKey: CGKeyCode = 21
let sessionTitle = "ScreenConnect - RUNNER - Connected"
/// The level of the pointer's own picture, when the system draws it as a window.
let cursorLevel = Int(CGWindowLevelForKey(.cursorWindow))

func stamp() -> String { String(format: "%.3f", ProcessInfo.processInfo.systemUptime) }
/// The time of day, as the system log writes it.
func clock() -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss.SSS"
    return formatter.string(from: Date())
}
func nowNanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

/// A log file other processes read. Safe from any thread.
final class Recorder: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    init(path: String) {
        FileManager.default.createFile(atPath: path, contents: nil)
        handle = FileHandle(forWritingAtPath: path)!
    }
    func note(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        handle.seekToEndOfFile()
        handle.write((stamp() + " " + text + "\n").data(using: .utf8)!)
    }
}

func linesOf(_ path: String) -> [String] {
    ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
}

// MARK: - Receiver: stands in for the session app

func describe(_ event: NSEvent) -> String {
    let flags = event.modifierFlags
    var mods: [String] = []
    if flags.contains(.command) { mods.append("cmd") }
    if flags.contains(.shift) { mods.append("shift") }
    if flags.contains(.control) { mods.append("ctrl") }
    if flags.contains(.option) { mods.append("opt") }
    let kind: String
    switch event.type {
    case .keyDown: kind = "keyDown"
    case .keyUp: kind = "keyUp"
    case .flagsChanged: kind = "flagsChanged"
    default: kind = "other"
    }
    let user = event.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0
    let repeated = event.type == .keyDown && event.isARepeat ? " repeat" : ""
    return "\(kind) key=\(event.keyCode) mods=[\(mods.joined(separator: "+"))] handed-over=\(user == marker ? "yes" : "no")\(repeated)"
}

final class KeyView: NSView {
    var recorder: Recorder?
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) { recorder?.note("view " + describe(event)) }
    override func keyUp(with event: NSEvent) { recorder?.note("view " + describe(event)) }
    override func flagsChanged(with event: NSEvent) { recorder?.note("view " + describe(event)) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        recorder?.note("view performKeyEquivalent " + describe(event))
        return false
    }
}

final class ReceiverState {
    var secure = false
    var ended = false
}

final class Counter: @unchecked Sendable {
    var count = 0
}

func runReceiver(logPath: String) {
    let recorder = Recorder(path: logPath)
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let window = NSWindow(contentRect: NSRect(x: 280, y: 180, width: 700, height: 460),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.title = sessionTitle
    window.collectionBehavior = [.fullScreenPrimary]
    let view = KeyView(frame: NSRect(x: 0, y: 0, width: 700, height: 460))
    view.recorder = recorder
    window.contentView = view
    let center = NotificationCenter.default
    var tokens: [NSObjectProtocol] = []
    tokens.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in recorder.note("state app active") })
    tokens.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in recorder.note("state app inactive") })
    tokens.append(center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { _ in recorder.note("state full screen entered") })
    tokens.append(center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { _ in recorder.note("state full screen left") })
    let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
        recorder.note("app " + describe(event))
        return event
    }
    let state = ReceiverState()
    var sources: [DispatchSourceSignal] = []
    func on(_ sig: Int32, _ action: @escaping () -> Void) {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler(handler: action)
        source.resume()
        sources.append(source)
    }
    // SIGUSR1: come to the front. SIGUSR2: Secure Input on, then off. SIGWINCH: into full screen, and out.
    // SIGHUP: the session "ends" (the title says Disconnected), and comes back.
    on(SIGUSR1) {
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    on(SIGUSR2) {
        state.secure.toggle()
        if state.secure { EnableSecureEventInput() } else { DisableSecureEventInput() }
        recorder.note("state secure input asked \(state.secure ? "on" : "off"), the system says \(IsSecureEventInputEnabled() ? "on" : "off")")
    }
    on(SIGWINCH) {
        recorder.note("state full screen asked")
        window.toggleFullScreen(nil)
    }
    on(SIGHUP) {
        state.ended.toggle()
        window.title = state.ended ? "ScreenConnect - RUNNER - Disconnected" : sessionTitle
        recorder.note("state title \(window.title)")
    }
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(view)
    app.activate(ignoringOtherApps: true)
    recorder.note("ready pid=\(getpid())")
    withExtendedLifetime((tokens, monitor, sources)) { app.run() }
}

// MARK: - Taps: the app's real code

/// What the taps process writes for the driver: "decide …", "trace …", "note …", "report …", "check false".
func runTaps(mode: String, delivery: KeyEventTap.Delivery, logPath: String, client: pid_t) {
    let recorder = Recorder(path: logPath)
    let app = NSApplication.shared
    // Like Speedy Bot itself: an app without a Dock icon. (Only a process set up as an app gets a true answer
    // to "which window is under the pointer".)
    app.setActivationPolicy(.accessory)
    @Sendable func name(_ keyCode: UInt16) -> String { keyCode == 49 ? "Space" : keyCode == 48 ? "Tab" : "key\(keyCode)" }
    var keep: [Any] = []
    signal(SIGTERM, SIG_IGN)
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)

    if mode == "controller" {
        // Exactly what the app does: AppState makes the controller, hands it the ticked shortcuts, and calls
        // sync() from a timer (every 1.5 s there).
        SpeedyShared.defaults.set(delivery.rawValue, forKey: SpeedyShared.sessionKeyDeliveryKey)
        let controller = MainActor.assumeIsolated { () -> SessionShortcutsController in
            let controller = SessionShortcutsController()
            controller.onNote = { note in recorder.note("note \(note ?? "(none)")") }
            controller.setShortcuts([.spotlight, .appSwitcher])
            return controller
        }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated { controller.sync() }
        }
        term.setEventHandler {
            MainActor.assumeIsolated { controller.setShortcuts([]) }
            recorder.note("stopped")
            exit(0)
        }
        keep.append(timer)
        keep.append(controller)
        recorder.note("ready controller delivery=\(MainActor.assumeIsolated { SessionShortcutsController.delivery.rawValue }) guarded=\(MainActor.assumeIsolated { SessionShortcutsController.guardedKeys().sorted() })")
    } else {
        let guarded = MainActor.assumeIsolated { SessionShortcutsController.guardedKeys() }
        let tap = KeyEventTap(client: client, shortcuts: [.spotlight, .appSwitcher], guarded: guarded, delivery: delivery,
                              decide: { client, keyCode in
                                  let start = nowNanos()
                                  let found = SessionPointer.look(client: client)
                                  let took = Double(nowNanos() - start) / 1_000_000
                                  recorder.note("decide \(name(keyCode)) place=\(found.place) took=\(String(format: "%.1f", took))ms (\(found.detail))")
                                  return found.place == .session
                              },
                              report: { why in recorder.note("report switched off by macOS: \(why)") },
                              trace: { keyCode, down, verdict in recorder.note("trace \(name(keyCode)) \(down ? "down" : "up") \(verdict)") })
        guard let placement = tap.start() else {
            recorder.note("refused")
            exit(1)
        }
        // Like the controller: one "no" can be a check that fell between ⌘ going down and the watcher hearing
        // of it; two in a row is the watcher being shown nothing.
        let inARow = Counter()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            if tap.check() { inARow.count = 0 } else { inARow.count += 1; recorder.note("check false, \(inARow.count) in a row") }
        }
        term.setEventHandler {
            tap.stop()
            recorder.note("stopped")
            exit(0)
        }
        keep.append(timer)
        keep.append(tap)
        recorder.note("ready direct placement=\(placement) watcher-only-listens=\(tap.watcherOnlyListens) delivery=\(delivery.rawValue) guarded=\(guarded.sorted())")
    }
    term.resume()
    withExtendedLifetime((keep, term)) { app.run() }
}

// MARK: - Driver: tools

/// Waits with the main run loop running, so the workspace's idea of the app in front stays current.
func pause(_ seconds: Double) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        _ = RunLoop.main.run(mode: .default, before: min(end, Date().addingTimeInterval(0.02)))
        usleep(2_000)   // a run loop with nothing to wait for returns at once
    }
}

func shell(_ path: String, _ arguments: [String]) -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return "(could not run \(path): \(error))" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}

enum Report {
    static var notices: [(String, String)] = []
    static var failures: [String] = []
    static var passes = 0
    static func notice(_ title: String, _ text: String) {
        notices.append((title, text))
        print("  >> \(title): \(text)")
    }
    static func expect(_ what: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        if ok {
            passes += 1
            print("  PASS \(what)")
        } else {
            let text = detail()
            failures.append(text.isEmpty ? what : "\(what) [\(text)]")
            print("  FAIL \(what)\(text.isEmpty ? "" : " [\(text)]")")
        }
    }
}

struct Front { var pid: pid_t; var name: String }

func frontApp() -> Front {
    pause(0.05)
    let app = NSWorkspace.shared.frontmostApplication
    return Front(pid: app?.processIdentifier ?? -1, name: app?.localizedName ?? "none")
}

struct Win {
    var number: Int
    var owner: String
    var pid: pid_t
    var layer: Int
    var alpha: Double
    var bounds: CGRect
    var name: String
    var text: String { "#\(number) \(owner) layer=\(layer) alpha=\(String(format: "%.2f", alpha)) at \(Int(bounds.minX)),\(Int(bounds.minY)) \(Int(bounds.width))x\(Int(bounds.height))\(name.isEmpty ? "" : " \"\(name)\"")" }
}

/// The windows on screen, front to back, every layer.
func windows() -> [Win] {
    guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
    return raw.map { d in
        var r = CGRect.zero
        if let bd = d[kCGWindowBounds as String] as? NSDictionary, let rr = CGRect(dictionaryRepresentation: bd) { r = rr }
        return Win(number: d[kCGWindowNumber as String] as? Int ?? 0, owner: d[kCGWindowOwnerName as String] as? String ?? "?",
                   pid: d[kCGWindowOwnerPID as String] as? pid_t ?? -1, layer: d[kCGWindowLayer as String] as? Int ?? -1,
                   alpha: d[kCGWindowAlpha as String] as? Double ?? 1, bounds: r, name: d[kCGWindowName as String] as? String ?? "")
    }
}

/// The visible windows, counted by owner, layer and size.
func windowCounts() -> [String: Int] {
    var out: [String: Int] = [:]
    for w in windows() where w.alpha > 0.01 {
        out["\(w.owner) layer=\(w.layer) \(Int(w.bounds.width))x\(Int(w.bounds.height))", default: 0] += 1
    }
    return out
}

func added(_ before: [String: Int], _ after: [String: Int]) -> [String] {
    after.compactMap { key, count in count > (before[key] ?? 0) ? key : nil }.sorted()
}

func name(ofPID pid: pid_t) -> String { NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?" }

struct TapInfo {
    var pid: pid_t
    var listenOnly: Bool
    var mask: UInt64
    var enabled: Bool
    var point: UInt32
    var text: String
}

/// Every event tap on this Mac, as Quartz lists them.
func tapList() -> [TapInfo] {
    var count: UInt32 = 0
    guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return [] }
    var list = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
    guard CGGetEventTapList(count, &list, &count) == .success else { return [] }
    return list.prefix(Int(count)).map { t in
        TapInfo(pid: t.tappingProcess, listenOnly: t.options == .listenOnly, mask: t.eventsOfInterest, enabled: t.enabled, point: t.tapPoint.rawValue,
                text: "tap at=\(t.tapPoint.rawValue) options=\(t.options.rawValue) mask=0x\(String(t.eventsOfInterest, radix: 16)) by \(name(ofPID: t.tappingProcess)) pid \(t.tappingProcess) enabled=\(t.enabled) avg=\(Int(t.avgUsecLatency))us max=\(Int(t.maxUsecLatency))us")
    }
}

let keyMask: UInt64 = (1 << UInt64(CGEventType.keyDown.rawValue)) | (1 << UInt64(CGEventType.keyUp.rawValue))
let flagsMask: UInt64 = 1 << UInt64(CGEventType.flagsChanged.rawValue)

enum Keyboard {
    static let source = CGEventSource(stateID: .hidSystemState)
    /// Stamp the keys entered from here on in the clock's ticks, the way keys from the keyboard itself are reported
    /// to reach the taps on Apple silicon. (Keys a program enters come stamped in nanoseconds.)
    static var stampInTicks = false
    /// One key event, entered where the keyboard's own events enter.
    static func post(_ key: CGKeyCode, down: Bool, flags: CGEventFlags, repeating: Bool = false) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { print("  (could not make a key event)"); return }
        event.flags = flags
        if repeating { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        if stampInTicks { event.timestamp = mach_absolute_time() }
        event.post(tap: .cghidEventTap)
    }
    static func tap(_ key: CGKeyCode, flags: CGEventFlags) {
        post(key, down: true, flags: flags); pause(0.06)
        post(key, down: false, flags: flags); pause(0.06)
    }
}

func movePointer(to point: CGPoint) {
    CGWarpMouseCursorPosition(point)
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    pause(0.25)
}

func click(at point: CGPoint) {
    let source = CGEventSource(stateID: .hidSystemState)
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        pause(0.08)
    }
}

/// The panels of these owners that are on screen (menu-bar items are left out by their height).
func panels(of owners: Set<String>) -> [Win] {
    windows().filter { owners.contains($0.owner) && $0.layer > 0 && $0.alpha > 0.01 && $0.bounds.height > 40 }
}

// MARK: - Driver: the processes it starts

/// A window that stands in for the session: this program's own receiver, or the Java one.
final class StandIn {
    enum Kind { case appKit, java }
    let kind: Kind
    private var process = Process()
    private(set) var logPath = ""
    private(set) var pid: pid_t = 0
    private var mark = 0

    init(_ kind: Kind) { self.kind = kind }

    func lines() -> [String] { linesOf(logPath) }
    func setMark() { mark = lines().count }
    var sinceMark: [String] { Array(lines().dropFirst(mark)) }
    var isRunning: Bool { process.isRunning }

    func launch(directory: String) -> Bool {
        logPath = directory + "/receiver-\(kind)-\(getpid())-\(Int(ProcessInfo.processInfo.systemUptime * 1000)).log"
        process = Process()
        switch kind {
        case .appKit:
            // The app's test for "this is the ScreenConnect client" goes by the bundle id or the app's name; for
            // a bare program the name is the file's name.
            let me = Bundle.main.executablePath ?? CommandLine.arguments[0]
            let copy = directory + "/ScreenConnect-stand-in"
            try? FileManager.default.removeItem(atPath: copy)
            do { try FileManager.default.copyItem(atPath: me, toPath: copy) } catch { print("  could not copy the program: \(error)"); return false }
            process.executableURL = URL(fileURLWithPath: copy)
            process.arguments = ["receiver", logPath]
        case .java:
            guard let java = ProcessInfo.processInfo.environment["CHECK_JAVA"], let classes = ProcessInfo.processInfo.environment["CHECK_JAVA_CLASSES"] else { return false }
            process.executableURL = URL(fileURLWithPath: java)
            process.arguments = ["-Xdock:name=ScreenConnect-stand-in", "-cp", classes, "Receiver", logPath]
        }
        do { try process.run() } catch { print("  could not start the \(kind) receiver: \(error)"); return false }
        var waited = 0
        while waited < 200, !lines().contains(where: { $0.contains(" ready ") }) { pause(0.1); waited += 1 }
        guard let ready = lines().first(where: { $0.contains(" ready ") }) else { return false }
        // The Java receiver is started by a launcher that may hand over to another process: go by what it says.
        if let said = ready.components(separatedBy: "pid=").last?.components(separatedBy: " ").first, let number = pid_t(said) { pid = number } else { pid = process.processIdentifier }
        print("  \(kind) receiver: \(ready)")
        return true
    }

    /// Makes it the app in front. False when it never got there.
    func bringToFront() -> Bool {
        guard process.isRunning else { return false }
        if frontApp().pid == pid { return true }
        for attempt in 0..<24 {
            switch attempt % 4 {
            case 0:
                if kind == .appKit { kill(pid, SIGUSR1) } else { FileManager.default.createFile(atPath: logPath + ".forward", contents: nil) }
            case 1: NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
            case 2: _ = shell("/usr/bin/osascript", ["-e", "tell application \"System Events\" to set frontmost of (first process whose unix id is \(pid)) to true"])
            default: break
            }
            pause(0.25)
            if frontApp().pid == pid { pause(0.3); return true }
        }
        return false
    }

    /// Its biggest ordinary window, in the coordinates the pointer uses.
    func window() -> Win? {
        windows().filter { $0.pid == pid && $0.alpha > 0.01 && $0.bounds.width > 100 }.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
    }

    /// The same, waited for: a window is not on screen the moment its app says it is ready.
    func windowOnceThere() -> Win? {
        for _ in 0..<80 {
            if let found = window() { return found }
            pause(0.1)
        }
        print("  no window of pid \(pid) on screen; its windows: \(windows().filter { $0.pid == pid }.map(\.text).joined(separator: "; "))")
        return nil
    }

    func stop() {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
    }

    // What it saw, for the AppKit receiver ("app …" lines come first for every event, then "view …").
    func handedOver(_ kind: String, _ key: CGKeyCode) -> Int {
        sinceMark.filter { $0.contains(" app \(kind) key=\(key) ") && $0.contains("handed-over=yes") }.count
    }
    func ordinary(_ kind: String, _ key: CGKeyCode) -> Int {
        sinceMark.filter { $0.contains(" app \(kind) key=\(key) ") && $0.contains("handed-over=no") }.count
    }
    func any(_ key: CGKeyCode) -> Int { sinceMark.filter { $0.contains(" key=\(key) ") }.count }
    // What it saw, for the Java receiver ("dispatcher pressed code=9 meta=true …").
    func java(_ kind: String, _ code: Int) -> [String] { sinceMark.filter { $0.contains(" dispatcher \(kind) code=\(code) ") } }
}

/// The process that runs the app's real code.
final class Taps {
    private var process = Process()
    private(set) var logPath = ""
    private var mark = 0
    var pid: pid_t { process.processIdentifier }
    var isRunning: Bool { process.isRunning }

    func lines() -> [String] { linesOf(logPath) }
    func setMark() { mark = lines().count }
    var sinceMark: [String] { Array(lines().dropFirst(mark)) }

    func launch(mode: String, delivery: String, client: pid_t, directory: String) -> Bool {
        logPath = directory + "/taps-\(mode)-\(delivery)-\(Int(ProcessInfo.processInfo.systemUptime * 1000)).log"
        process = Process()
        process.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        process.arguments = ["taps", mode, delivery, logPath, String(client)]
        do { try process.run() } catch { print("  could not start the taps: \(error)"); return false }
        var waited = 0
        while waited < 100, !lines().contains(where: { $0.contains(" ready ") || $0.contains(" refused") }) { pause(0.1); waited += 1 }
        let ready = lines().first { $0.contains(" ready ") }
        print("  taps: \(ready ?? lines().joined(separator: " | "))")
        return ready != nil
    }

    /// Asks it to stop the way the app stops (SIGTERM), and waits for it.
    func stop() {
        guard process.isRunning else { return }
        kill(pid, SIGTERM)
        var waited = 0
        while process.isRunning, waited < 50 { pause(0.1); waited += 1 }
        if process.isRunning { process.terminate(); process.waitUntilExit() }
    }

    /// The taps this process has in the system right now.
    func inSystem() -> [TapInfo] { tapList().filter { $0.pid == pid } }
}

// MARK: - Driver: one hold of Command

struct Seen {
    var inFront = false
    var fronts = ""
    var switchedAway = false
    var newHeld: [String] = []
    var newAfter: [String] = []

    var dock: Bool { newHeld.contains { $0.hasPrefix("Dock ") } }
    /// What appeared that is neither the app switcher nor an ordinary window: Spotlight, under whatever name.
    var panels: [String] { Array(Set(newHeld + newAfter)).filter { !$0.hasPrefix("Dock ") && !$0.contains(" layer=0 ") && !$0.contains(" layer=\(cursorLevel) ") }.sorted() }
    var spotlight: Bool { !panels.isEmpty }
    var panelOwners: Set<String> { Set(panels.compactMap { $0.components(separatedBy: " layer=").first }) }
    var switcher: Bool { dock || switchedAway }
    var thisMacActed: Bool { switcher || spotlight }
    var what: String { "app in front: \(fronts); new while ⌘ was held: \(newHeld.isEmpty ? "nothing" : newHeld.joined(separator: ", ")); new afterwards: \(newAfter.isEmpty ? "nothing" : newAfter.joined(separator: ", "))" }
}

enum Run {
    static var number = 0
    static var receiver = StandIn(.appKit)
    static var taps = Taps()
    static var directory = NSTemporaryDirectory()
    static var over = CGPoint.zero
    static var beside = CGPoint.zero
    static var latency = ""
}

/// Everything of the screenshot tool that is on screen, under the names seen so far.
func screenshotThings() -> [Win] {
    windows().filter { $0.alpha > 0.01 && ($0.owner == "Screenshot" || $0.owner.lowercased().contains("screencapture")) }
}

/// The screenshot tool's big windows (its crosshair's overlay, its shield).
func screenshotWindows() -> [Win] {
    screenshotThings().filter { $0.layer > 0 && $0.bounds.width >= 600 }
}

func text(_ list: [Win]) -> String { list.isEmpty ? "nothing" : list.map(\.text).joined(separator: "; ") }

/// The screenshot tool's programs that are running, by name: "screencapture" takes the picture, "screencaptureui"
/// draws for it.
func screenshotPrograms() -> [String] {
    shell("/usr/bin/pgrep", ["-l", "screencapture"]).split(separator: "\n").compactMap { $0.split(separator: " ").last.map(String.init) }.sorted()
}

/// Waits for the screenshot tool's big windows to go. Says after how many seconds they had; nil if they stayed.
func toolGone(within seconds: Double) -> Double? {
    let start = nowNanos()
    while Double(nowNanos() - start) / 1_000_000_000 < seconds {
        if screenshotWindows().isEmpty { return Double(nowNanos() - start) / 1_000_000_000 }
        pause(0.1)
    }
    return nil
}

/// This Mac's own search: Spotlight up to macOS 26, Siri's panel on macOS 27.
let searchOwners: Set<String> = ["Spotlight", "Siri"]

/// Closes this Mac's search: Escape; then a click on a spot its panel does not cover (with results showing it
/// reaches over the middle of the receiver's window); then its own shortcut, pressed beside the session.
func closePanels(of owners: Set<String>) {
    Keyboard.tap(escapeKey, flags: [])
    Keyboard.tap(escapeKey, flags: [])
    pause(0.6)
    var left = panels(of: owners)
    if !left.isEmpty {
        let display = CGDisplayBounds(CGMainDisplayID())
        let spots = [Run.beside, CGPoint(x: display.minX + 40, y: display.maxY - 140), CGPoint(x: display.maxX - 40, y: display.maxY - 140)]
        if let spot = spots.first(where: { point in !left.contains { $0.bounds.insetBy(dx: -8, dy: -8).contains(point) } }) {
            click(at: spot)
            pause(0.6)
            left = panels(of: owners)
        }
    }
    if !left.isEmpty {
        let was = CGEvent(source: nil)?.location
        movePointer(to: Run.beside)
        for attempt in 0..<2 where !left.isEmpty {
            commandThen(spaceKey)
            Keyboard.post(commandKey, down: false, flags: [])
            pause(0.8)
            left = panels(of: owners)
            if !left.isEmpty, attempt == 0 {
                // The shortcut may only have handed the keyboard back to the panel.
                Keyboard.tap(escapeKey, flags: [])
                Keyboard.tap(escapeKey, flags: [])
                pause(0.6)
                left = panels(of: owners)
            }
        }
        if let was { movePointer(to: was) }
    }
    if !left.isEmpty { print("  (still on screen: \(text(left)))") }
}

/// Before a trial: this Mac's search closed (an earlier trial can leave it open), and the receiver in front.
@discardableResult
func ready() -> Bool {
    if !panels(of: searchOwners).isEmpty {
        print("  (this Mac's search was open; closing it first)")
        closePanels(of: searchOwners)
    }
    return Run.receiver.bringToFront()
}

/// One hold of Command with the receiver in front. `keys` presses what the trial is about, starting with Command,
/// and returns with Command still down. The screen is looked at while Command is held and after it is let go.
/// `open` runs before anything is tidied away.
@discardableResult
func hold(_ title: String, pointer: CGPoint?, keys: () -> Void, open: ((Seen) -> Void)? = nil, tidy: Bool = true) -> Seen {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). \(title)")
    var seen = Seen()
    let receiver = Run.receiver
    seen.inFront = ready()
    if !seen.inFront { print("  the receiver did not come to the front (in front: \(frontApp().name))") }
    if let pointer { movePointer(to: pointer) }
    pause(0.7)   // the controller looks at the app in front twice a second
    let cursors = windows().filter { $0.layer >= cursorLevel && $0.alpha > 0.01 }
    if !cursors.isEmpty { print("  the pointer's own picture is a window just now: \(cursors.map(\.text).joined(separator: "; "))") }
    let before = windowCounts()
    let front0 = frontApp()
    receiver.setMark()
    Run.taps.setMark()
    keys()
    pause(0.8)
    let held = windowCounts()
    let front1 = frontApp()
    Keyboard.post(commandKey, down: false, flags: [])
    pause(1.3)
    let after = windowCounts()
    let front2 = frontApp()
    seen.switchedAway = front2.pid != receiver.pid
    seen.newHeld = added(before, held)
    seen.newAfter = added(before, after)
    seen.fronts = "\(front0.name) -> \(front1.name) (⌘ held) -> \(front2.name) (released)"
    print("  " + seen.what)
    print("  the receiver saw:")
    for line in receiver.sinceMark { print("    " + line) }
    if receiver.sinceMark.isEmpty { print("    (nothing)") }
    if Run.taps.isRunning || !Run.taps.sinceMark.isEmpty {
        print("  the taps said:")
        for line in Run.taps.sinceMark { print("    " + line) }
        if Run.taps.sinceMark.isEmpty { print("    (nothing)") }
    }
    // How long the system says the taps took, whenever that changes.
    let latency = Run.taps.inSystem().map { "mask=0x\(String($0.mask, radix: 16)) avg=\($0.text.components(separatedBy: " avg=").last ?? "?")" }.joined(separator: "; ")
    if !latency.isEmpty, latency != Run.latency {
        print("  the taps' times, as the system lists them: \(latency)")
        Run.latency = latency
    }
    open?(seen)
    if tidy, seen.spotlight { closePanels(of: seen.panelOwners) }
    return seen
}

func commandThen(_ key: CGKeyCode, afterMicroseconds delay: useconds_t = 60_000) {
    Keyboard.post(commandKey, down: true, flags: .maskCommand)
    if delay > 0 { usleep(delay) }
    Keyboard.post(key, down: true, flags: .maskCommand)
    pause(0.06)
    Keyboard.post(key, down: false, flags: .maskCommand)
    pause(0.06)
}

func keyName(_ key: CGKeyCode) -> String { key == tabKey ? "⌘Tab" : key == spaceKey ? "⌘Space" : "⌘key\(key)" }

/// The shortcut is pressed over the session: it has to arrive there, press and release, and this Mac must not act.
func expectRemote(_ label: String, _ key: CGKeyCode, pointer: CGPoint? = nil, delay: useconds_t = 60_000) {
    let seen = hold("\(keyName(key)) with the pointer over the session (\(label))", pointer: pointer ?? Run.over, keys: { commandThen(key, afterMicroseconds: delay) })
    let r = Run.receiver
    Report.expect("\(label): \(keyName(key)) over the session reaches the session app, press and release",
                  r.handedOver("keyDown", key) == 1 && r.handedOver("keyUp", key) == 1,
                  "presses \(r.handedOver("keyDown", key)), releases \(r.handedOver("keyUp", key)); \(seen.what)")
    Report.expect("\(label): \(keyName(key)) over the session does nothing on this Mac", !seen.thisMacActed, seen.what)
}

/// The shortcut is pressed where it belongs to this Mac: this Mac has to act, and the session app must not get it.
func expectLocal(_ label: String, _ key: CGKeyCode, pointer: CGPoint?, why: String, keys: (() -> Void)? = nil, wantsAction: Bool = true) {
    let seen = hold("\(keyName(key)) \(why) (\(label))", pointer: pointer, keys: keys ?? { commandThen(key) })
    let r = Run.receiver
    Report.expect("\(label): \(keyName(key)) \(why) is not sent to the session app", r.handedOver("keyDown", key) == 0 && r.handedOver("keyUp", key) == 0,
                  "presses \(r.handedOver("keyDown", key)), releases \(r.handedOver("keyUp", key))")
    if wantsAction {
        Report.expect("\(label): \(keyName(key)) \(why) works on this Mac", key == tabKey ? seen.switcher : seen.spotlight, seen.what)
    }
}

// MARK: - Driver: the scenarios

/// The things every way of running the taps has to get right.
func basics(_ label: String) {
    expectRemote(label, tabKey)
    expectRemote(label, spaceKey)
    expectLocal(label, tabKey, pointer: Run.beside, why: "with the pointer beside the session")
    expectLocal(label, spaceKey, pointer: Run.beside, why: "with the pointer beside the session")
    // And once more over the session: the taps have been through another app coming forward by now.
    expectRemote(label + ", again", tabKey)
}

func details(_ label: String, direct: Bool) {
    let r = Run.receiver
    // Three times Tab, then back once with Shift, all in one hold of Command.
    var seen = hold("⌘Tab Tab Tab, then ⇧⌘Tab, in one hold (\(label))", pointer: Run.over, keys: {
        Keyboard.post(commandKey, down: true, flags: .maskCommand); pause(0.06)
        for _ in 0..<3 { Keyboard.tap(tabKey, flags: .maskCommand) }
        Keyboard.post(shiftKey, down: true, flags: [.maskCommand, .maskShift]); pause(0.06)
        Keyboard.tap(tabKey, flags: [.maskCommand, .maskShift])
        Keyboard.post(shiftKey, down: false, flags: .maskCommand); pause(0.06)
    })
    let shifted = r.sinceMark.filter { $0.contains(" app keyDown key=48 ") && $0.contains("shift") && $0.contains("handed-over=yes") }.count
    Report.expect("\(label): four presses of Tab in one hold all reach the session app, the last with Shift",
                  r.handedOver("keyDown", tabKey) == 4 && r.handedOver("keyUp", tabKey) == 4 && shifted == 1 && !seen.thisMacActed,
                  "presses \(r.handedOver("keyDown", tabKey)), releases \(r.handedOver("keyUp", tabKey)), with Shift \(shifted); \(seen.what)")
    if direct {
        let asked = Run.taps.sinceMark.filter { $0.contains(" decide ") }.count
        Report.expect("\(label): the pointer is asked about once per hold", asked == 1, "asked \(asked) times")
    }

    // Q in the remote switcher: held back, so it cannot quit the session app here.
    seen = hold("⌘Tab then Q in the same hold (\(label))", pointer: Run.over, keys: {
        commandThen(tabKey)
        Keyboard.tap(qKey, flags: .maskCommand)
    })
    Report.expect("\(label): Q during a hold that went to the session reaches nobody", r.handedOver("keyDown", tabKey) == 1 && r.any(qKey) == 0 && !seen.thisMacActed,
                  "Tab presses \(r.handedOver("keyDown", tabKey)), events for Q \(r.any(qKey)); \(seen.what)")
    seen = hold("⌘Q on its own (\(label))", pointer: Run.over, keys: { commandThen(qKey) })
    Report.expect("\(label): ⌘Q outside such a hold is left alone", r.ordinary("keyDown", qKey) == 1, "ordinary presses of Q at the receiver: \(r.ordinary("keyDown", qKey))")

    // A key that is held repeats; the session gets one press.
    seen = hold("⌘Tab held down, repeating (\(label))", pointer: Run.over, keys: {
        Keyboard.post(commandKey, down: true, flags: .maskCommand); pause(0.06)
        Keyboard.post(tabKey, down: true, flags: .maskCommand); pause(0.05)
        for _ in 0..<4 { Keyboard.post(tabKey, down: true, flags: .maskCommand, repeating: true); pause(0.04) }
        Keyboard.post(tabKey, down: false, flags: .maskCommand); pause(0.06)
    })
    Report.expect("\(label): a held Tab counts once", r.handedOver("keyDown", tabKey) == 1 && r.handedOver("keyUp", tabKey) == 1 && !seen.thisMacActed,
                  "presses \(r.handedOver("keyDown", tabKey)), releases \(r.handedOver("keyUp", tabKey)); \(seen.what)")

    // Tab in the same instant as Command.
    var caught = 0, both = 0, lost = 0, missed = 0, order: [String] = []
    for _ in 0..<5 {
        seen = hold("⌘Tab with no time between ⌘ and Tab (\(label))", pointer: Run.over, keys: { commandThen(tabKey, afterMicroseconds: 0) })
        let got = r.handedOver("keyDown", tabKey) > 0
        if got, !seen.thisMacActed { caught += 1 } else if got { both += 1 } else if seen.thisMacActed { missed += 1 } else { lost += 1 }
        let lines = r.sinceMark
        if let flag = lines.firstIndex(where: { $0.contains(" app flagsChanged ") && $0.contains("cmd") }), let tab = lines.firstIndex(where: { $0.contains(" app keyDown key=48 ") }) {
            order.append(flag < tab ? "⌘ first" : "Tab first")
        }
    }
    Report.notice("\(label): Tab in the same instant as ⌘", "of 5: caught \(caught), stayed on this Mac \(missed), on both \(both), on neither \(lost); at the receiver: \(order.joined(separator: ", "))")
    Report.expect("\(label): a Tab in the same instant as ⌘ never works on both machines, and is never lost", both == 0 && lost == 0, "both \(both), neither \(lost)")

    // Ordinary typing, and the same keys with other modifiers, never go through the taps.
    ready()
    movePointer(to: Run.over)
    r.setMark(); Run.taps.setMark()
    Keyboard.tap(kKey, flags: [])
    Keyboard.tap(tabKey, flags: [])
    Keyboard.tap(spaceKey, flags: [])
    let plainSpace = r.ordinary("keyDown", spaceKey)
    // ⌃Space is the app's own Password key, and may be this Mac's shortcut for the input source.
    Keyboard.post(59, down: true, flags: .maskControl); pause(0.05)
    Keyboard.tap(spaceKey, flags: .maskControl)
    Keyboard.post(59, down: false, flags: []); pause(0.3)
    Report.expect("\(label): plain keys arrive the ordinary way, and ⌃Space is not sent to the session",
                  r.ordinary("keyDown", kKey) == 1 && r.ordinary("keyDown", tabKey) == 1 && plainSpace == 1 && r.handedOver("keyDown", spaceKey) == 0 && r.handedOver("keyDown", tabKey) == 0,
                  "k \(r.ordinary("keyDown", kKey)), Tab \(r.ordinary("keyDown", tabKey)), Space \(plainSpace), then with ⌃Space \(r.ordinary("keyDown", spaceKey)); handed over \(r.handedOver("keyDown", spaceKey))")
    if direct {
        Report.expect("\(label): the taps had nothing to say about them", Run.taps.sinceMark.isEmpty, Run.taps.sinceMark.joined(separator: " | "))
    }

    // This Mac's own search is open: ⌘Space with the pointer over the session closes it again, here.
    var opened = false
    var closedByShortcut = false
    hold("⌘Space beside the session, to open this Mac's search (\(label))", pointer: Run.beside, keys: { commandThen(spaceKey) }, open: { first in
        opened = first.spotlight
        guard opened else { return }
        let owners = first.panelOwners
        movePointer(to: Run.over)
        r.setMark(); Run.taps.setMark()
        commandThen(spaceKey)
        pause(0.5)
        Keyboard.post(commandKey, down: false, flags: [])
        pause(1.0)
        closedByShortcut = panels(of: owners).isEmpty
        print("  with this Mac's search open and the pointer over the session, the receiver saw: \(r.sinceMark.isEmpty ? "(nothing)" : r.sinceMark.joined(separator: " | "))")
        print("  the taps said: \(Run.taps.sinceMark.isEmpty ? "(nothing)" : Run.taps.sinceMark.joined(separator: " | "))")
        Report.expect("\(label): with this Mac's search open, ⌘Space over the session stays on this Mac", r.handedOver("keyDown", spaceKey) == 0, "handed over \(r.handedOver("keyDown", spaceKey))")
        Report.expect("\(label): and closes the search again", closedByShortcut)
    })
    if !opened { Report.notice("\(label): this Mac's search open", "the search did not open, so this was not tried") }

    // A screenshot in progress (⇧⌘4, then Space with ⌘ still down, which is ⌘Space by its flags). Space belongs to
    // the screenshot: once its crosshair is up, and also when it follows so fast that nothing is on screen yet.
    for (wait, what) in [(1.2, "once the crosshair is up"), (0.03, "at once")] {
        seen = hold("⇧⌘4, then Space with ⌘ still down, \(what) (\(label))", pointer: Run.over, keys: {
            Keyboard.post(commandKey, down: true, flags: .maskCommand); pause(0.05)
            Keyboard.post(shiftKey, down: true, flags: [.maskCommand, .maskShift]); pause(0.05)
            Keyboard.tap(fourKey, flags: [.maskCommand, .maskShift])
            Keyboard.post(shiftKey, down: false, flags: .maskCommand)
            usleep(useconds_t(wait * 1_000_000))
            let tool = screenshotWindows()
            Keyboard.tap(spaceKey, flags: .maskCommand)
            print("  the screenshot tool's windows as Space went down: \(tool.isEmpty ? "none yet" : tool.map(\.text).joined(separator: "; "))")
        }, tidy: false)
        let selecting = !screenshotWindows().isEmpty || seen.newHeld.contains { $0.hasPrefix("Screenshot ") || $0.lowercased().contains("screencapture") }
        let handed = r.handedOver("keyDown", spaceKey)
        let said = Run.taps.sinceMark.joined(separator: " | ")
        // Out of the screenshot again, and out of this Mac's search if the fast Space opened it. The tool's window
        // stays for some seconds after Escape; how long is written down.
        Keyboard.tap(escapeKey, flags: [])
        pause(0.4)
        Keyboard.tap(escapeKey, flags: [])
        let gone = toolGone(within: 12)
        if !panels(of: searchOwners).isEmpty { closePanels(of: searchOwners) }
        print("  the screenshot tool's window \(gone.map { "was gone " + String(format: "%.1f", $0 + 0.5) + " s after the first Escape" } ?? "is still on screen: " + text(screenshotWindows()))")
        if selecting {
            Report.expect("\(label): Space after ⇧⌘4, \(what), is not sent to the session", handed == 0, "handed over \(handed); taps: \(said)")
        } else {
            Report.notice("\(label): screenshot, Space \(what)", "no screenshot began (\(seen.what)); Space was handed over \(handed) times; taps: \(said)")
        }
    }
    // And the session has its shortcuts back once the screenshot is over.
    expectRemote(label + ", after the screenshots", tabKey)
}

/// The taps only exist while the session app is in front, and the key tap is only on while Command is held.
func lifetime(_ label: String, other: pid_t) {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). The taps in the system (\(label))")
    let r = Run.receiver
    ready()
    movePointer(to: Run.over)
    pause(1.2)
    func state() -> (text: String, watcher: TapInfo?, keys: TapInfo?) {
        let mine = Run.taps.inSystem()
        return (mine.map(\.text).joined(separator: "; "), mine.first { $0.mask == flagsMask }, mine.first { $0.mask == keyMask })
    }
    let idle = state()
    print("  session app in front: \(idle.text)")
    Report.expect("\(label): with the session app in front there are two taps: a listening one for modifier keys, switched on, and one for keys, switched off",
                  Run.taps.inSystem().count == 2 && idle.watcher?.listenOnly == true && idle.watcher?.enabled == true && idle.keys?.listenOnly == false && idle.keys?.enabled == false,
                  idle.text)
    Keyboard.post(commandKey, down: true, flags: .maskCommand)
    pause(0.15)
    let held = state()
    print("  ⌘ held: \(held.text)")
    Keyboard.post(commandKey, down: false, flags: [])
    pause(0.3)
    let released = state()
    print("  ⌘ released: \(released.text)")
    Report.expect("\(label): the key tap is on while ⌘ is held and off again afterwards", held.keys?.enabled == true && released.keys?.enabled == false,
                  "held: \(held.text) | released: \(released.text)")
    // A hold that this Mac got needs no watching.
    movePointer(to: Run.beside)
    Keyboard.post(commandKey, down: true, flags: .maskCommand); pause(0.06)
    Keyboard.post(spaceKey, down: true, flags: .maskCommand); pause(0.15)
    let local = state()
    Keyboard.post(spaceKey, down: false, flags: .maskCommand); pause(0.06)
    Keyboard.post(commandKey, down: false, flags: []); pause(0.8)
    print("  ⌘ held after a ⌘Space that stayed on this Mac: \(local.text)")
    Report.expect("\(label): once a hold belongs to this Mac the key tap is off for the rest of it", local.keys?.enabled == false, local.text)
    closePanels(of: searchOwners)
    movePointer(to: Run.over)

    _ = shell("/usr/bin/open", ["-a", "TextEdit"])
    var waited = 0
    while waited < 30, frontApp().pid != other { pause(0.1); waited += 1 }
    pause(1.0)
    let away = Run.taps.inSystem()
    print("  \(frontApp().name) in front: \(away.isEmpty ? "no taps" : away.map(\.text).joined(separator: "; "))")
    Report.expect("\(label): with another app in front there are no taps at all", frontApp().pid != r.pid && away.isEmpty, "in front: \(frontApp().name); \(away.map(\.text).joined(separator: "; "))")
    ready()
    pause(1.2)
    Report.expect("\(label): and they are back when the session app is", Run.taps.inSystem().count == 2, Run.taps.inSystem().map(\.text).joined(separator: "; "))
}

/// A password field has the keyboard: macOS hides key presses from the taps. The app has to say so, and the
/// shortcuts stay with this Mac.
func secureInput(_ label: String) {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). Secure Input (\(label))")
    let r = Run.receiver, taps = Run.taps
    ready()
    taps.setMark()
    kill(r.pid, SIGUSR2)
    pause(2.0)
    let on = IsSecureEventInputEnabled()
    let said = taps.sinceMark.contains { $0.contains(" note ") && $0.contains("Secure Input") }
    print("  Secure Input on: \(on); the taps said: \(taps.sinceMark.joined(separator: " | "))")
    Report.expect("\(label): the app says that a password field has the keyboard", on && said, "Secure Input on=\(on); notes: \(taps.sinceMark.joined(separator: " | "))")
    let seen = hold("⌘Tab over the session with Secure Input on (\(label))", pointer: Run.over, keys: { commandThen(tabKey) })
    Report.expect("\(label): with Secure Input on, ⌘Tab is not sent to the session app", r.handedOver("keyDown", tabKey) == 0, "handed over \(r.handedOver("keyDown", tabKey))")
    Report.notice("\(label): with Secure Input on", "this Mac's switcher worked=\(seen.switcher); \(seen.what)")
    ready()
    taps.setMark()
    kill(r.pid, SIGUSR2)
    pause(2.0)
    let cleared = taps.sinceMark.contains { $0.contains(" note (none)") }
    Report.expect("\(label): and takes the note back when the password field lets go", !IsSecureEventInputEnabled() && cleared, "Secure Input on=\(IsSecureEventInputEnabled()); notes: \(taps.sinceMark.joined(separator: " | "))")
    expectRemote(label + ", after Secure Input", tabKey)
}

/// The app is quit (or the feature switched off) while a key that went to the session is still down.
func stoppedMidHold(_ label: String) {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). The taps go away while Tab is down (\(label))")
    let r = Run.receiver
    ready()
    movePointer(to: Run.over)
    pause(0.8)
    r.setMark()
    Keyboard.post(commandKey, down: true, flags: .maskCommand); pause(0.06)
    Keyboard.post(tabKey, down: true, flags: .maskCommand); pause(0.3)
    let pressed = r.handedOver("keyDown", tabKey)
    Run.taps.stop()
    pause(0.4)
    let released = r.handedOver("keyUp", tabKey)
    let left = Run.taps.inSystem().count
    print("  before the keys were let go, the receiver saw: \(r.sinceMark.joined(separator: " | "))")
    Keyboard.post(tabKey, down: false, flags: .maskCommand); pause(0.06)
    Keyboard.post(commandKey, down: false, flags: []); pause(0.5)
    Report.expect("\(label): a key the session app was given is let go there when the taps go away", pressed == 1 && released == 1 && left == 0,
                  "presses \(pressed), releases \(released), taps left \(left)")
    print("  the taps' last words: \(Run.taps.lines().suffix(3).joined(separator: " | "))")
}

/// A session that fills the screen: the middle is the session's, the top edge is this Mac's.
func fullScreen(_ label: String, display: CGRect) {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). The session in full screen (\(label))")
    let r = Run.receiver
    ready()
    r.setMark()
    kill(r.pid, SIGWINCH)
    var waited = 0
    while waited < 80, !r.sinceMark.contains(where: { $0.contains("full screen entered") }) { pause(0.1); waited += 1 }
    guard r.sinceMark.contains(where: { $0.contains("full screen entered") }) else {
        Report.notice("\(label): full screen", "the receiver did not go into full screen; not tried")
        return
    }
    pause(1.5)
    let middle = CGPoint(x: display.midX, y: display.midY)
    for w in windows().prefix(12) { print("    " + w.text) }
    expectRemote(label + ", full screen", spaceKey, pointer: middle)
    expectRemote(label + ", full screen", tabKey, pointer: middle)
    // Straight to the top edge and press at once, before the menu bar has come down.
    let top = CGPoint(x: display.midX, y: display.minY)
    expectLocal(label + ", full screen", spaceKey, pointer: middle, why: "with the pointer pushed to the top edge of the screen a moment before", keys: {
        CGWarpMouseCursorPosition(top)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: top, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(30_000)
        print("  the pointer is at \(CGEvent(source: nil).map { "\(Int($0.location.x)),\(Int($0.location.y))" } ?? "?"); menu bar on screen: \(windows().contains { $0.owner == "Window Server" && $0.name == "Menubar" && $0.alpha > 0.01 })")
        commandThen(spaceKey)
    })
    // And once it has come down.
    expectLocal(label + ", full screen", tabKey, pointer: top, why: "with the pointer resting at the top edge of the screen")
    for w in windows().prefix(8) { print("    " + w.text) }
    movePointer(to: middle)
    ready()
    r.setMark()
    kill(r.pid, SIGWINCH)
    waited = 0
    while waited < 80, !r.sinceMark.contains(where: { $0.contains("full screen left") }) { pause(0.1); waited += 1 }
    pause(1.5)
}

/// The session has ended: its window is still there, and ⌘Tab has to work on this Mac.
func endedSession(_ label: String) {
    let r = Run.receiver
    ready()
    r.setMark()
    kill(r.pid, SIGHUP)
    pause(0.8)
    let title = r.window()?.name ?? ""
    guard title.hasSuffix("Disconnected") else {
        Report.notice("\(label): ended session", "the window's title could not be read as changed (\"\(title)\"); not tried")
        kill(r.pid, SIGHUP)
        return
    }
    expectLocal(label, tabKey, pointer: Run.over, why: "over a session whose title says Disconnected")
    ready()
    kill(r.pid, SIGHUP)
    pause(0.8)
    expectRemote(label + ", connected again", tabKey)
}

/// What a tap is told when it asks, while it is still holding a key event up, whether that key is down.
/// (Filled in and read on the main thread only.)
enum HeldKey {
    static var key: CGKeyCode = 80
    static var presses: [Bool] = []
    static var releases: [Bool] = []
}

func heldKeyCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .keyDown || type == .keyUp, event.getIntegerValueField(.keyboardEventKeycode) == Int64(HeldKey.key) {
        let listed = CGEventSource.keyState(.hidSystemState, key: HeldKey.key)
        if type == .keyDown { HeldKey.presses.append(listed) } else { HeldKey.releases.append(listed) }
    }
    return Unmanaged.passUnretained(event)
}

/// A tap that takes the same key out of the stream, the way the app's key tap takes a shortcut.
func takenKeyCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .keyDown || type == .keyUp, event.getIntegerValueField(.keyboardEventKeycode) == Int64(HeldKey.key) {
        let listed = CGEventSource.keyState(.hidSystemState, key: HeldKey.key)
        if type == .keyDown { HeldKey.presses.append(listed) } else { HeldKey.releases.append(listed) }
        return nil
    }
    return Unmanaged.passUnretained(event)
}

/// The stamps a tap in front of all others sees on presses of F19. (Filled in and read on the main thread only.)
enum Stamps {
    static var seen: [UInt64] = []
}

func stampCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .keyDown, event.getIntegerValueField(.keyboardEventKeycode) == 80 { Stamps.seen.append(event.timestamp) }
    return Unmanaged.passUnretained(event)
}

/// Keys from the keyboard itself are reported to reach the taps stamped in the clock's ticks on Apple silicon (41.67
/// ns each); keys a program enters come stamped in nanoseconds. Read in the wrong unit, every key from the keyboard
/// would look old, and a key that comes too late stays on this Mac. A ⌘Tab stamped in ticks has to work as well.
func ticksStamped(_ label: String) {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). Keys stamped in the clock's ticks (\(label))")
    var timebase = mach_timebase_info_data_t()
    _ = mach_timebase_info(&timebase)
    // First: does a stamp put on a key before it is entered reach the taps as it was?
    Stamps.seen = []
    var kept = false
    var said = "no tap could be made here"
    if let watch = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: keyMask,
                                     callback: stampCallback, userInfo: nil) {
        let source = CFMachPortCreateRunLoopSource(nil, watch, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        pause(0.1)
        let before = mach_absolute_time()
        Keyboard.stampInTicks = true
        Keyboard.tap(80, flags: [])
        Keyboard.stampInTicks = false
        let after = mach_absolute_time()
        pause(0.2)
        CGEvent.tapEnable(tap: watch, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        CFMachPortInvalidate(watch)
        if let stamp = Stamps.seen.first {
            kept = stamp >= before && stamp <= after
            said = "a key stamped between \(before) and \(after) in ticks (a tick is \(timebase.numer)/\(timebase.denom) ns) reached a tap stamped \(stamp), \(kept ? "as it was" : "stamped anew"); nanoseconds since startup: \(nowNanos())"
        } else {
            said = "the tap saw no key"
        }
    }
    Report.notice("\(label): a key's stamp on its way to the taps", said)
    guard kept, timebase.numer != timebase.denom else {
        Report.notice("\(label): a shortcut stamped in the clock's ticks", kept ? "a tick is a nanosecond here, so this says nothing new" : "not tried as meant: the stamp did not reach the taps as it was")
        return
    }
    Keyboard.stampInTicks = true
    expectRemote(label + ", stamped in the clock's ticks", tabKey)
    expectLocal(label + ", stamped in the clock's ticks", spaceKey, pointer: Run.beside, why: "with the pointer beside the session")
    Keyboard.stampInTicks = false
}

/// While `--check-session-keys` runs from Terminal, the app leaves the shortcuts to it: the check says so every
/// second. Once it says it is done, or has not been heard from for a few seconds, the app takes them back.
func checkStepsAside(_ label: String) {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). A check run from Terminal (\(label))")
    @Sendable func say(_ what: String) {
        DistributedNotificationCenter.default().postNotificationName(SessionShortcutsController.checkNotice, object: what, userInfo: nil, deliverImmediately: true)
    }
    say("running")
    let beat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in say("running") }
    pause(0.8)
    expectLocal(label + ", while a check from Terminal runs", tabKey, pointer: Run.over, why: "over the session while a check from Terminal runs")
    beat.invalidate()
    let notes = Run.taps.lines().filter { $0.contains("note ") }
    Report.expect("\(label): the window says that a check from Terminal has the shortcuts", notes.contains { $0.contains("check run from Terminal") }, notes.suffix(3).joined(separator: " | "))
    say("done")
    pause(0.8)
    expectRemote(label + ", once the check from Terminal is done", tabKey)
    // A check that stops without a word (Control-C) is let go of a few seconds later.
    say("running")
    pause(4.5)
    expectRemote(label + ", a few seconds after a check from Terminal was last heard from", tabKey)
}

/// What the system counts, against what reaches a tap where the keyboard's events enter.
func counters() {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). The system's count of modifier-key events")
    func counts() -> (hid: UInt32, session: UInt32) {
        (CGEventSource.counterForEventType(.hidSystemState, eventType: .flagsChanged), CGEventSource.counterForEventType(.combinedSessionState, eventType: .flagsChanged))
    }
    func modifier(_ down: Bool, source: CGEventSourceStateID) -> CGEvent? {
        let event = CGEvent(keyboardEventSource: CGEventSource(stateID: source), virtualKey: 58, keyDown: down)
        event?.flags = down ? .maskAlternate : []
        return event
    }
    var out: [String] = []
    func measure(_ what: String, _ post: (CGEvent) -> Void, source: CGEventSourceStateID) {
        let before = counts()
        for i in 0..<4 {
            if let event = modifier(i % 2 == 0, source: source) { post(event) }
            pause(0.05)
        }
        pause(0.2)
        let after = counts()
        out.append("\(what): keyboard count +\(after.hid &- before.hid), session count +\(after.session &- before.session)")
    }
    measure("4 entered where the keyboard's enter", { $0.post(tap: .cghidEventTap) }, source: .hidSystemState)
    measure("4 entered at the login session", { $0.post(tap: .cgSessionEventTap) }, source: .combinedSessionState)
    measure("4 entered behind the system's shortcut handling", { $0.post(tap: .cgAnnotatedSessionEventTap) }, source: .privateState)
    let pid = Run.receiver.pid
    measure("4 posted to a process", { $0.postToPid(pid) }, source: .privateState)
    Report.notice("modifier-key counts", out.joined(separator: " | "))

    // The taps ask the system which keys are down (a key that went down before the key tap was on). Its answer
    // has to follow keys that are entered the way this check enters them. How soon it does, seen from here,
    // says little: entering a key only hands it to the system, which takes it up a moment later.
    let f19: CGKeyCode = 80
    func isDown() -> Bool { CGEventSource.keyState(.hidSystemState, key: f19) }
    var states: [String] = ["before: \(isDown())"]
    Keyboard.post(f19, down: true, flags: [])
    states.append("at once: \(isDown())")
    usleep(1_000); states.append("after 1 ms: \(isDown())")
    usleep(20_000)
    let downInTime = isDown()
    states.append("after 21 ms: \(downInTime)")
    Keyboard.post(f19, down: false, flags: [])
    states.append("let go, at once: \(isDown())")
    usleep(20_000)
    let upInTime = !isDown()
    states.append("after 20 ms: \(!upInTime)")
    Report.notice("the system's idea of a key entered here being down", states.joined(separator: ", "))
    Report.expect("the system lists a key entered here as down within 21 ms, and as up again within 20 ms of its release", downInTime && upInTime, states.joined(separator: ", "))

    // What the app's rule for a key pressed in the same instant as ⌘ rests on: once a key press has come as far
    // as the place where the taps sit, the system lists that key as down. A tap that holds the press up and
    // asks before it lets the press go on finds out. (Served from this thread: pause() runs its run loop.)
    HeldKey.key = f19
    HeldKey.presses = []
    HeldKey.releases = []
    if let holder = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: keyMask,
                                      callback: heldKeyCallback, userInfo: nil) {
        let source = CFMachPortCreateRunLoopSource(nil, holder, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        pause(0.1)
        let tries = 10
        for _ in 0..<tries {
            Keyboard.post(f19, down: true, flags: []); pause(0.04)
            Keyboard.post(f19, down: false, flags: []); pause(0.04)
        }
        pause(0.2)
        CGEvent.tapEnable(tap: holder, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        CFMachPortInvalidate(holder)
        let listedAtPress = HeldKey.presses.filter { $0 }.count
        let listedAtRelease = HeldKey.releases.filter { $0 }.count
        Report.notice("a key press held up by a tap", "of \(tries) presses the tap saw \(HeldKey.presses.count), and the system listed the key as down already at \(listedAtPress) of them; of \(tries) releases it saw \(HeldKey.releases.count), and the key was still listed as down at \(listedAtRelease) of them")
    } else {
        Report.notice("a key press held up by a tap", "no tap could be made here; not tried")
    }

    // And a press that a tap takes out of the stream, as the app's key tap does with a shortcut: does the system
    // ever list that key as down? (If not, its list says nothing about whether a taken key is still held.)
    HeldKey.presses = []
    HeldKey.releases = []
    if let taker = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: keyMask,
                                     callback: takenKeyCallback, userInfo: nil) {
        let source = CFMachPortCreateRunLoopSource(nil, taker, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        pause(0.1)
        let tries = 10
        var soon = 0, later = 0
        for _ in 0..<tries {
            Keyboard.post(f19, down: true, flags: []); pause(0.03)
            if isDown() { soon += 1 }
            pause(0.25)
            if isDown() { later += 1 }
            Keyboard.post(f19, down: false, flags: []); pause(0.04)
        }
        pause(0.2)
        let left = isDown()
        CGEvent.tapEnable(tap: taker, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        CFMachPortInvalidate(taker)
        Report.notice("a key press that a tap takes out of the stream", "of \(tries) presses the tap took \(HeldKey.presses.count) (and \(HeldKey.releases.count) releases); the system listed the key as down 30 ms after the press at \(soon) of them, and 280 ms after it at \(later); listed as down once all were let go: \(left)")
    } else {
        Report.notice("a key press that a tap takes out of the stream", "no tap could be made here; not tried")
    }

    // Is a tap really on (or off) by the time the call that asks for it returns?
    if let probe = CGEvent.tapCreate(tap: .cghidEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: flagsMask,
                                     callback: { _, _, event, _ in Unmanaged.passUnretained(event) }, userInfo: nil) {
        func listed() -> Bool? { tapList().first { $0.pid == getpid() && $0.mask == flagsMask }?.enabled }
        var followed = 0, tries = 0
        var took: [Double] = []
        for i in 0..<20 {
            let on = i % 2 == 1
            let start = nowNanos()
            CGEvent.tapEnable(tap: probe, enable: on)
            took.append(Double(nowNanos() - start) / 1_000)
            tries += 1
            if listed() == on { followed += 1 }
            usleep(5_000)
        }
        CFMachPortInvalidate(probe)
        Report.notice("switching a tap on and off", "the system's list had followed by the time the call returned \(followed) of \(tries) times; the call took \(Int(took.reduce(0, +) / Double(took.count))) µs on average, \(Int(took.max() ?? 0)) µs at most")
    } else {
        Report.notice("switching a tap on and off", "no tap could be made here; not tried")
    }
}

/// ⇧⌘ and a key of the top row, everything let go again: one of macOS's own screenshot shortcuts.
func screenshotShortcut(_ key: CGKeyCode) {
    Keyboard.post(commandKey, down: true, flags: .maskCommand); pause(0.05)
    Keyboard.post(shiftKey, down: true, flags: [.maskCommand, .maskShift]); pause(0.05)
    Keyboard.tap(key, flags: [.maskCommand, .maskShift])
    Keyboard.post(shiftKey, down: false, flags: .maskCommand); pause(0.05)
    Keyboard.post(commandKey, down: false, flags: [])
}

/// Presses the mouse button at one point, moves to another and lets go.
func drag(from start: CGPoint, to end: CGPoint) {
    let source = CGEventSource(stateID: .hidSystemState)
    CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left)?.post(tap: .cghidEventTap)
    pause(0.12)
    for step in 1...8 {
        let point = CGPoint(x: start.x + (end.x - start.x) * CGFloat(step) / 8, y: start.y + (end.y - start.y) * CGFloat(step) / 8)
        CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        pause(0.04)
    }
    CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left)?.post(tap: .cghidEventTap)
    pause(0.1)
}

/// One ⌘Tab, pressed at once and with the pointer where it is. What became of it.
func tabNow() -> (handed: Int, released: Int, acted: Bool, said: String) {
    let r = Run.receiver
    r.setMark(); Run.taps.setMark()
    let before = windowCounts()
    commandThen(tabKey)
    pause(0.3)
    let held = windowCounts()
    Keyboard.post(commandKey, down: false, flags: [])
    pause(0.8)
    let acted = added(before, held).contains { $0.hasPrefix("Dock ") } || frontApp().pid != r.pid
    print("  the receiver saw: \(r.sinceMark.isEmpty ? "(nothing)" : r.sinceMark.joined(separator: " | "))")
    print("  the taps said: \(Run.taps.sinceMark.isEmpty ? "(nothing)" : Run.taps.sinceMark.joined(separator: " | "))")
    return (r.handedOver("keyDown", tabKey), r.handedOver("keyUp", tabKey), acted, Run.taps.sinceMark.joined(separator: " | "))
}

/// The screenshot tool keeps its window over the whole screen for seconds after a screenshot is taken or given up
/// (earlier runs: still listed four seconds after Escape). A shortcut pressed over the session in that time is
/// the session's like any other: the tech takes a screenshot and carries straight on in the session.
func afterScreenshot(_ label: String) {
    for (what, dragging) in [("given up with Escape", false), ("taken by dragging", true)] {
        Run.number += 1
        print("\n=== \(clock()) \(Run.number). ⌘Tab over the session right after a screenshot was \(what) (\(label))")
        guard ready() else {
            Report.notice("\(label): after a screenshot \(what)", "the receiver did not come to the front; not tried")
            continue
        }
        movePointer(to: Run.over)
        pause(0.8)
        screenshotShortcut(fourKey)
        pause(1.2)
        let picking = screenshotThings()
        let programsPicking = screenshotPrograms()
        print("  while the screenshot is being picked, of the screenshot tool on screen: \(text(picking)); its programs running: \(programsPicking.joined(separator: ", "))")
        if dragging {
            drag(from: CGPoint(x: Run.over.x - 120, y: Run.over.y - 80), to: CGPoint(x: Run.over.x + 30, y: Run.over.y + 20))
        } else {
            Keyboard.tap(escapeKey, flags: [])
        }
        let ended = nowNanos()
        pause(0.5)
        let left = screenshotWindows()
        let programsLeft = screenshotPrograms()
        print("  half a second after it was \(what): \(text(screenshotThings())); its programs running: \(programsLeft.joined(separator: ", "))")
        // Where the program that takes the picture can be seen running, it tells whether the screenshot is over.
        if programsPicking.contains("screencapture"), programsLeft.contains("screencapture") {
            Report.notice("\(label): after a screenshot \(what)", "the screenshot was not over half a second later (its program was still running); not tried as meant")
        } else {
            let tab = tabNow()
            Report.expect("\(label): ⌘Tab over the session, half a second after a screenshot was \(what), goes to the session",
                          tab.handed == 1 && tab.released == 1 && !tab.acted,
                          "presses \(tab.handed), releases \(tab.released), this Mac acted: \(tab.acted); the screenshot tool's windows then: \(text(left)); taps: \(tab.said)")
        }
        if !screenshotPrograms().contains("screencapture") {
            let stayed = toolGone(within: 15).map { _ in String(format: "%.1f s", Double(nowNanos() - ended) / 1_000_000_000) }
            Report.notice("\(label): the screenshot tool's window once a screenshot was \(what)",
                          "a screenshot began: \(!picking.isEmpty) (programs: \(programsPicking.joined(separator: ", "))); half a second after it ended its screen-sized window was still listed: \(!left.isEmpty) (programs: \(programsLeft.joined(separator: ", "))); the window was gone \(stayed.map { $0 + " after the screenshot ended" } ?? "not within 15 s")")
        } else {
            Keyboard.tap(escapeKey, flags: [])
            pause(0.4)
            Keyboard.tap(escapeKey, flags: [])
            _ = toolGone(within: 12)
        }
        if !panels(of: searchOwners).isEmpty { closePanels(of: searchOwners) }
    }

    // While the screenshot is still being picked, in a hold of ⌘ of its own. Which machine gets it depends on what
    // the system says is under the pointer then (macOS 27 lays a shield of the tool's there); it must only be one.
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). ⌘Tab over the session, in a hold of ⌘ of its own, while a screenshot is being picked (\(label))")
    guard ready() else {
        Report.notice("\(label): ⌘Tab while a screenshot is being picked", "the receiver did not come to the front; not tried")
        return
    }
    movePointer(to: Run.over)
    pause(0.8)
    screenshotShortcut(fourKey)
    pause(1.2)
    let picking = screenshotThings()
    let programs = screenshotPrograms()
    let tab = tabNow()
    Report.notice("\(label): ⌘Tab in a hold of its own while a screenshot is being picked",
                  "handed to the session \(tab.handed) times, this Mac acted: \(tab.acted); of the screenshot tool on screen: \(text(picking)); its programs running: \(programs.joined(separator: ", ")); taps: \(tab.said)")
    Report.expect("\(label): a ⌘Tab pressed while a screenshot is being picked never works on both machines", !(tab.handed > 0 && tab.acted),
                  "handed over \(tab.handed), this Mac acted: \(tab.acted)")
    Keyboard.tap(escapeKey, flags: [])
    pause(0.4)
    Keyboard.tap(escapeKey, flags: [])
    _ = toolGone(within: 12)
    if !panels(of: searchOwners).isEmpty { closePanels(of: searchOwners) }
}

/// Command is let go before the key that went to the session. The key's release still has to reach the session
/// app: once, and when the key really is let go. (The app looks after held keys twice a second here.)
func commandUpFirst(_ label: String) {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). ⌘ let go before Tab (\(label))")
    let r = Run.receiver
    ready()
    movePointer(to: Run.over)
    pause(0.8)
    r.setMark(); Run.taps.setMark()
    Keyboard.post(commandKey, down: true, flags: .maskCommand); pause(0.06)
    Keyboard.post(tabKey, down: true, flags: .maskCommand); pause(0.15)
    let pressed = r.handedOver("keyDown", tabKey)
    Keyboard.post(commandKey, down: false, flags: [])
    pause(2.6)
    let early = r.handedOver("keyUp", tabKey)
    let whileDown = Run.taps.inSystem().first { $0.mask == keyMask }?.enabled
    Keyboard.post(tabKey, down: false, flags: []); pause(0.5)
    let released = r.handedOver("keyUp", tabKey), stray = r.ordinary("keyUp", tabKey)
    let afterwards = Run.taps.inSystem().first { $0.mask == keyMask }?.enabled
    print("  the receiver saw: \(r.sinceMark.joined(separator: " | "))")
    print("  the taps said: \(Run.taps.sinceMark.isEmpty ? "(nothing)" : Run.taps.sinceMark.joined(separator: " | "))")
    Report.expect("\(label): with ⌘ let go first, the session app is told of Tab's release once, and when Tab is let go",
                  pressed == 1 && early == 0 && released == 1 && stray == 0,
                  "presses \(pressed); releases before Tab was let go \(early), in all \(released); releases that came the ordinary way \(stray)")
    Report.expect("\(label): the key tap stays on until that Tab is let go, and is off afterwards", whileDown == true && afterwards == false,
                  "while Tab was down: \(String(describing: whileDown)), afterwards: \(String(describing: afterwards))")
}

/// A password field takes the keyboard while a key that went to the session is still down. Its release will not
/// be seen then, so the session app has to be told that the key was let go.
func secureInputMidHold(_ label: String) {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). Secure Input comes on while Tab is down (\(label))")
    let r = Run.receiver
    ready()
    movePointer(to: Run.over)
    pause(0.8)
    r.setMark(); Run.taps.setMark()
    Keyboard.post(commandKey, down: true, flags: .maskCommand); pause(0.06)
    Keyboard.post(tabKey, down: true, flags: .maskCommand); pause(0.15)
    let pressed = r.handedOver("keyDown", tabKey)
    Keyboard.post(commandKey, down: false, flags: []); pause(0.1)
    kill(r.pid, SIGUSR2)
    pause(2.2)
    let on = IsSecureEventInputEnabled()
    let told = r.handedOver("keyUp", tabKey)
    Keyboard.post(tabKey, down: false, flags: []); pause(0.3)
    kill(r.pid, SIGUSR2)
    pause(1.5)
    let inAll = r.handedOver("keyUp", tabKey)
    let keyTap = Run.taps.inSystem().first { $0.mask == keyMask }?.enabled
    print("  the receiver saw: \(r.sinceMark.joined(separator: " | "))")
    print("  the taps said: \(Run.taps.sinceMark.isEmpty ? "(nothing)" : Run.taps.sinceMark.joined(separator: " | "))")
    if on, pressed == 1 {
        // Told while Tab was still down (the system's list never showed the taken press) or only once it was let
        // go (the list did show it): either is right, and which one it was is itself worth knowing.
        Report.expect("\(label): a key the session app was given is let go there when a password field takes the keyboard",
                      inAll == 1 && keyTap == false && !IsSecureEventInputEnabled(),
                      "releases handed over in all \(inAll); key tap on afterwards: \(String(describing: keyTap)); Secure Input still on: \(IsSecureEventInputEnabled())")
        Report.notice("\(label): Secure Input while Tab is down", told == 1 ? "the release was handed over while Tab was still down" : "the release was handed over once Tab was let go")
    } else {
        Report.notice("\(label): Secure Input while Tab is down", "not tried as meant: Secure Input came on=\(on), Tab presses handed over=\(pressed), releases \(inAll)")
    }
}

/// The release of a key that went to the session is lost: a password field has the keyboard for a moment, between
/// two of the app's looks, just as the key is let go. The next press of that key tells the session it was let go.
func lostRelease(_ label: String) {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). Tab's release is lost, then Tab is pressed again (\(label))")
    let r = Run.receiver
    ready()
    movePointer(to: Run.over)
    pause(0.8)
    r.setMark(); Run.taps.setMark()
    Keyboard.post(commandKey, down: true, flags: .maskCommand); pause(0.06)
    Keyboard.post(tabKey, down: true, flags: .maskCommand); pause(0.15)
    let pressed = r.handedOver("keyDown", tabKey)
    Keyboard.post(commandKey, down: false, flags: []); pause(0.1)
    kill(r.pid, SIGUSR2); pause(0.08)
    let on = IsSecureEventInputEnabled()
    Keyboard.post(tabKey, down: false, flags: []); pause(0.03)
    kill(r.pid, SIGUSR2)
    pause(1.6)
    let before = r.handedOver("keyUp", tabKey)
    let waiting = Run.taps.inSystem().first { $0.mask == keyMask }?.enabled
    Keyboard.post(tabKey, down: true, flags: []); pause(0.1)
    Keyboard.post(tabKey, down: false, flags: []); pause(0.6)
    let inAll = r.handedOver("keyUp", tabKey), pressesInAll = r.handedOver("keyDown", tabKey)
    let keyTap = Run.taps.inSystem().first { $0.mask == keyMask }?.enabled
    print("  the receiver saw: \(r.sinceMark.joined(separator: " | "))")
    print("  the taps said: \(Run.taps.sinceMark.isEmpty ? "(nothing)" : Run.taps.sinceMark.joined(separator: " | "))")
    guard on, pressed == 1 else {
        Report.notice("\(label): Tab's release lost", "not tried as meant: Secure Input came on=\(on), Tab presses handed over=\(pressed)")
        return
    }
    Report.expect("\(label): a key whose release was lost is let go in the session app once, and the next press of it stays on this Mac",
                  inAll == 1 && pressesInAll == 1 && keyTap == false && !IsSecureEventInputEnabled(),
                  "releases handed over \(inAll), presses \(pressesInAll); key tap on afterwards: \(String(describing: keyTap)); Secure Input still on: \(IsSecureEventInputEnabled())")
    Report.notice("\(label): Tab's release lost",
                  before == 1 ? "the session was told before Tab was pressed again (the release was seen, or a look fell while the password field had the keyboard)"
                              : "the session was told when Tab was pressed again; until then the key tap was on: \(String(describing: waiting))")
}

/// Stands in for another program's key tap that sits behind the app's taps and takes its time over every press
/// of Tab. While a press waits there, the system does not list the key as down yet. (Main thread only.)
enum Slow {
    static var delay: useconds_t = 5_000
    static var held = 0
}

func slowTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .keyDown, event.getIntegerValueField(.keyboardEventKeycode) == Int64(tabKey) {
        Slow.held += 1
        usleep(Slow.delay)
    }
    return Unmanaged.passUnretained(event)
}

/// How often the app has written down, so far, each of its three reasons for keeping a hold of Command on this
/// Mac: a shortcut key was down before ⌘; one was let go whose press never came by; the other one was down unseen.
func safeguardCounts() -> [Int] {
    pause(1.5)   // the system log is written a moment behind
    let logged = shell("/usr/bin/log", ["show", "--last", "30m", "--style", "compact", "--predicate", "subsystem == \"net.fm.speedybot\""])
    let lines = logged.split(separator: "\n").map(String.init)
    return ["was down before ⌘ was", "whose press never came by", "whose press did not come by in this hold"].map { reason in lines.filter { $0.contains(reason) }.count }
}

/// ⌘ and Tab in the same instant, with another program's tap behind the app's that holds Tab's press up. When
/// that Tab got by before the key tap was on, the app cannot see it as down yet (the system lists a key only
/// once its press is past every tap). It has to tell from what follows: Tab's release, or the other shortcut
/// pressed while Tab is still down. Either way one hold must go to one machine.
func slowTapBehind(_ label: String) {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). ⌘ and Tab in the same instant, with a slow tap behind the app's (\(label))")
    guard let slow = CGEvent.tapCreate(tap: .cghidEventTap, place: .tailAppendEventTap, options: .defaultTap, eventsOfInterest: keyMask,
                                       callback: slowTapCallback, userInfo: nil) else {
        Report.notice("\(label): a slow tap behind the app's", "no tap could be made here; not tried")
        return
    }
    CGEvent.tapEnable(tap: slow, enable: false)
    let source = CFMachPortCreateRunLoopSource(nil, slow, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    let r = Run.receiver
    let before = safeguardCounts()
    Slow.held = 0
    var rows: [String] = []
    var parted: [String] = []
    for then in ["Tab again", "Space while Tab is still down"] {
        var session = 0, here = 0
        for _ in 0..<6 {
            guard ready() else { continue }
            movePointer(to: Run.over)
            pause(0.5)
            let windowsBefore = windowCounts()
            r.setMark(); Run.taps.setMark()
            // Only on while the keys are pressed: this thread answers for it, and must not be busy elsewhere.
            CGEvent.tapEnable(tap: slow, enable: true)
            Keyboard.post(commandKey, down: true, flags: .maskCommand)
            Keyboard.post(tabKey, down: true, flags: .maskCommand); pause(0.05)
            if then == "Tab again" {
                Keyboard.post(tabKey, down: false, flags: .maskCommand); pause(0.12)
                Keyboard.post(tabKey, down: true, flags: .maskCommand); pause(0.05)
                Keyboard.post(tabKey, down: false, flags: .maskCommand); pause(0.25)
            } else {
                Keyboard.post(spaceKey, down: true, flags: .maskCommand); pause(0.05)
                Keyboard.post(spaceKey, down: false, flags: .maskCommand); pause(0.05)
                Keyboard.post(tabKey, down: false, flags: .maskCommand); pause(0.25)
            }
            CGEvent.tapEnable(tap: slow, enable: false)
            let windowsHeld = windowCounts()
            Keyboard.post(commandKey, down: false, flags: [])
            pause(0.6)
            let tabs = r.handedOver("keyDown", tabKey), spaces = r.handedOver("keyDown", spaceKey)
            let wanted = then == "Tab again" ? (tabs: 2, spaces: 0) : (tabs: 1, spaces: 1)
            let new = added(windowsBefore, windowsHeld)
            let acted = new.contains { $0.hasPrefix("Dock ") } || frontApp().pid != r.pid
            if tabs == wanted.tabs, spaces == wanted.spaces, !acted {
                session += 1
            } else if tabs == 0, spaces == 0, acted {
                here += 1
            } else {
                parted.append("then \(then): handed over Tab \(tabs) of \(wanted.tabs), Space \(spaces) of \(wanted.spaces), this Mac acted: \(acted) (new: \(new.joined(separator: ", "))); taps: \(Run.taps.sinceMark.joined(separator: " | "))")
            }
            if !panels(of: searchOwners).isEmpty { closePanels(of: searchOwners) }
        }
        rows.append("then \(then): session \(session), this Mac \(here)")
    }
    CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
    CFMachPortInvalidate(slow)
    let after = safeguardCounts()
    for row in rows { print("  " + row) }
    for line in parted { print("  PARTED " + line) }
    Report.notice("\(label): ⌘ and Tab in the same instant, a slow tap behind the app's",
                  "\(rows.joined(separator: " | ")); the slow tap held \(Slow.held) presses of Tab up for \(Slow.delay / 1000) ms each; meanwhile the app kept a hold on this Mac \(after[0] - before[0]) times because a shortcut key was down before ⌘, \(after[1] - before[1]) times because one was let go whose press never came by, \(after[2] - before[2]) times because the other one was down unseen")
    Report.expect("\(label): with another program's tap holding Tab up, one hold still never works on both machines", parted.isEmpty, parted.joined(separator: " || "))
}

/// ⌘, then Tab twice in the same hold, with less and less time between ⌘ and the first Tab. Whatever becomes of
/// the first Tab, the second has to go the same way: one hold, one machine.
func gapSeries(_ label: String) {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). ⌘, then Tab twice, ever closer together (\(label))")
    let r = Run.receiver
    var rows: [String] = []
    var parted: [String] = []
    let gaps: [useconds_t] = [20_000, 10_000, 5_000, 3_000, 2_000, 1_000, 500, 200, 0]
    for gap in gaps {
        var session = 0, here = 0, measured: [Double] = []
        for _ in 0..<5 {
            guard ready() else { continue }
            movePointer(to: Run.over)
            pause(0.5)
            let before = windowCounts()
            r.setMark(); Run.taps.setMark()
            Keyboard.post(commandKey, down: true, flags: .maskCommand)
            let start = nowNanos()
            if gap > 0 { usleep(gap) }
            measured.append(Double(nowNanos() - start) / 1_000)
            Keyboard.post(tabKey, down: true, flags: .maskCommand); pause(0.05)
            Keyboard.post(tabKey, down: false, flags: .maskCommand); pause(0.12)
            Keyboard.post(tabKey, down: true, flags: .maskCommand); pause(0.05)
            Keyboard.post(tabKey, down: false, flags: .maskCommand); pause(0.25)
            let held = windowCounts()
            Keyboard.post(commandKey, down: false, flags: [])
            pause(0.6)
            let handed = r.handedOver("keyDown", tabKey)
            let acted = added(before, held).contains { $0.hasPrefix("Dock ") } || frontApp().pid != r.pid
            if handed == 2, !acted {
                session += 1
            } else if handed == 0, acted {
                here += 1
            } else {
                parted.append("\(gap) µs: handed over \(handed) of 2, this Mac acted: \(acted); taps: \(Run.taps.sinceMark.joined(separator: " | "))")
            }
        }
        let average = measured.isEmpty ? 0 : measured.reduce(0, +) / Double(measured.count)
        rows.append("\(gap) µs asked (\(Int(average)) µs measured): session \(session), this Mac \(here)")
    }
    for row in rows { print("  " + row) }
    for line in parted { print("  PARTED " + line) }
    Report.notice("\(label): ⌘ then Tab twice, by the time between ⌘ and the first Tab", rows.joined(separator: " | "))
    Report.expect("\(label): two Tabs in one hold always go the same way, however close ⌘ and the first Tab are", parted.isEmpty, parted.joined(separator: " || "))
}

func runDriver() {
    print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("accessibility trusted: \(AXIsProcessTrusted())  may post events: \(CGPreflightPostEventAccess())  may listen to events: \(CGPreflightListenEventAccess())  screen capture: \(CGPreflightScreenCaptureAccess())")
    let directory = NSTemporaryDirectory() + "session-shortcuts-\(getpid())"
    try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    Run.directory = directory
    let display = CGDisplayBounds(CGMainDisplayID())
    // Something to switch to with ⌘Tab.
    _ = shell("/usr/bin/open", ["-a", "TextEdit"])
    pause(3)
    let textEdit = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.TextEdit" }?.processIdentifier ?? -1
    let receiver = Run.receiver
    guard receiver.launch(directory: directory), receiver.bringToFront(), let window = receiver.windowOnceThere() else {
        Report.expect("the stand-in for the session app starts and comes to the front", false, "in front: \(frontApp().name)")
        return
    }
    Run.over = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
    Run.beside = CGPoint(x: max(display.minX + 30, window.bounds.minX - 120), y: window.bounds.midY)
    let app = NSRunningApplication(processIdentifier: receiver.pid)
    let isClient = MainActor.assumeIsolated { app.map { FrontmostAppGate.isScreenConnect($0) } ?? false }
    print("receiver: \(window.text); known to the system as \"\(app?.localizedName ?? "?")\" (\(app?.bundleIdentifier ?? "no bundle id")); the app takes it for the ScreenConnect client: \(isClient)")
    print("pointer over the session: \(Int(Run.over.x)),\(Int(Run.over.y)); beside it: \(Int(Run.beside.x)),\(Int(Run.beside.y)); display \(Int(display.width))x\(Int(display.height)); TextEdit pid \(textEdit)")
    for t in tapList() { print("  other taps: " + t.text) }
    Report.notice("environment", "macOS \(ProcessInfo.processInfo.operatingSystemVersionString); trusted=\(AXIsProcessTrusted()) post=\(CGPreflightPostEventAccess()) listen=\(CGPreflightListenEventAccess()) titles readable=\(CGPreflightScreenCaptureAccess()); the app takes the stand-in for the ScreenConnect client=\(isClient); taps of others=\(tapList().count)")
    Report.expect("the app's own test takes the stand-in for the ScreenConnect client", isClient)

    // --- Nothing running: this Mac acts on both shortcuts (otherwise nothing below proves anything).
    var seen = hold("⌘Tab, no taps (control)", pointer: Run.over, keys: { commandThen(tabKey) })
    Report.expect("control: without the taps ⌘Tab works on this Mac", seen.switcher, seen.what)
    seen = hold("⌘Space, no taps (control)", pointer: Run.over, keys: { commandThen(spaceKey) })
    Report.expect("control: without the taps ⌘Space works on this Mac", seen.spotlight, seen.what)
    counters()

    // --- The controller, as the app runs it.
    if Run.taps.launch(mode: "controller", delivery: "process", client: 0, directory: directory) {
        basics("the app's controller")
        ticksStamped("the app's controller")
        checkStepsAside("the app's controller")
        lifetime("the app's controller", other: textEdit)
        details("the app's controller", direct: false)
        commandUpFirst("the app's controller")
        slowTapBehind("the app's controller")
        secureInput("the app's controller")
        secureInputMidHold("the app's controller")
        lostRelease("the app's controller")
        endedSession("the app's controller")
        fullScreen("the app's controller", display: display)
        stoppedMidHold("the app's controller")
    } else {
        Report.expect("the controller starts", false, Run.taps.lines().joined(separator: " | "))
    }
    Run.taps.stop()

    // --- The key taps on their own, with the app's pointer test, saying what they decide.
    _ = receiver.bringToFront()
    if Run.taps.launch(mode: "direct", delivery: "process", client: receiver.pid, directory: directory) {
        basics("key taps, posted to the process")
        ticksStamped("key taps, posted to the process")
        details("key taps, posted to the process", direct: true)
        let took = Run.taps.lines().compactMap { line -> Double? in
            guard line.contains(" decide "), let part = line.components(separatedBy: "took=").last?.components(separatedBy: "ms").first else { return nil }
            return Double(part)
        }
        if !took.isEmpty {
            Report.notice("the pointer question", "asked \(took.count) times; took \(String(format: "%.1f", took.reduce(0, +) / Double(took.count))) ms on average, \(String(format: "%.1f", took.max() ?? 0)) ms at most")
            Report.expect("the pointer question is answered well inside the time macOS allows a tap", (took.max() ?? 0) < 200, "\(took.max() ?? 0) ms")
        }
        Report.notice("the taps' own latency, as the system measured it", Run.taps.inSystem().map(\.text).joined(separator: "; "))
        let doubts = Run.taps.lines().filter { $0.contains("check false") }
        let deaf = doubts.filter { !$0.hasSuffix(" 1 in a row") }.count
        Report.expect("the taps never thought macOS was hiding the keyboard from them", deaf == 0, doubts.joined(separator: " | "))
        if !doubts.isEmpty { Report.notice("the watcher's own check", "said no \(doubts.count) times, \(deaf) of them twice or more in a row") }
        gapSeries("key taps, posted to the process")
        commandUpFirst("key taps, posted to the process")
        slowTapBehind("key taps, posted to the process")
        secureInputMidHold("key taps, posted to the process")
        lostRelease("key taps, posted to the process")
        afterScreenshot("key taps, posted to the process")
        stoppedMidHold("key taps, posted to the process")
    } else {
        Report.expect("the key taps start", false, Run.taps.lines().joined(separator: " | "))
    }
    Run.taps.stop()

    // --- The other way of handing a key over.
    _ = receiver.bringToFront()
    if Run.taps.launch(mode: "direct", delivery: "front", client: receiver.pid, directory: directory) {
        basics("key taps, put back for the app in front")
        stoppedMidHold("key taps, put back for the app in front")
    } else {
        Report.expect("the key taps start (second way)", false, Run.taps.lines().joined(separator: " | "))
    }
    Run.taps.stop()
    receiver.stop()

    // --- A Java window, like the real client.
    javaReceiver(directory: directory)

    print("\n=== What the app wrote to the system log")
    let logged = shell("/usr/bin/log", ["show", "--last", "30m", "--style", "compact", "--predicate", "subsystem == \"net.fm.speedybot\""])
    let lines = logged.split(separator: "\n").map(String.init)
    for line in lines.suffix(260) { print("  " + line) }
    func count(_ text: String) -> Int { lines.filter { $0.contains(text) }.count }
    Report.notice("the app's log", "\(lines.count) lines; to the session: \(count("goes to the session")), stayed on this Mac: \(count("stays on this Mac (pointer")); a hold kept here because a shortcut key was down before ⌘: \(count("was down before ⌘ was")), because one was let go whose press never came by: \(count("whose press never came by")), because the other one was down unseen: \(count("whose press did not come by in this hold")), because a press came too late: \(count("too late to be sent"))")
}

/// The ScreenConnect client is a Java program. What does Java make of keys that are handed over?
func javaReceiver(directory: String) {
    Run.number += 1
    print("\n=== \(clock()) \(Run.number). A Java window as the session app")
    let java = StandIn(.java)
    Run.receiver = java
    guard ProcessInfo.processInfo.environment["CHECK_JAVA"] != nil else {
        Report.notice("Java", "no Java on this machine; not tried")
        return
    }
    guard java.launch(directory: directory), java.bringToFront(), let window = java.windowOnceThere() else {
        Report.notice("Java", "the Java window did not start or come to the front (in front: \(frontApp().name)); not tried. Its log: \(java.lines().joined(separator: " | "))")
        java.stop()
        return
    }
    defer { java.stop() }
    Run.over = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
    click(at: Run.over)   // Java gives its window the keyboard on a click
    pause(0.5)
    let app = NSRunningApplication(processIdentifier: java.pid)
    let isClient = MainActor.assumeIsolated { app.map { FrontmostAppGate.isScreenConnect($0) } ?? false }
    print("  Java window: \(window.text); known to the system as \"\(app?.localizedName ?? "?")\" (\(app?.bundleIdentifier ?? "no bundle id")); taken for the ScreenConnect client: \(isClient)")
    print("  its log so far: \(java.lines().joined(separator: " | "))")

    // Without the taps Java never hears of ⌘Tab.
    var seen = hold("Java: ⌘Tab, no taps (control)", pointer: Run.over, keys: { commandThen(tabKey) })
    let control = "Tab pressed at Java \(java.java("pressed", 9).count) times, this Mac's switcher worked=\(seen.switcher)"
    seen = hold("Java: plain k, then ⌘k, no taps (control)", pointer: Run.over, keys: {
        Keyboard.tap(kKey, flags: [])
        commandThen(kKey)
    })
    Report.notice("Java, no taps", "\(control); k pressed \(java.java("pressed", 75).count) times (one of them with ⌘: \(java.java("pressed", 75).contains { $0.contains("meta=true") })), ⌘ itself pressed \(java.java("pressed", 157).count) times; \(java.sinceMark.count) lines")
    guard java.java("pressed", 75).count >= 1 else {
        Report.notice("Java", "the Java window does not get ordinary keys here, so nothing can be learnt from it; its log: \(java.sinceMark.joined(separator: " | "))")
        return
    }

    for delivery in ["process", "front"] {
        let label = delivery == "process" ? "Java, posted to the process" : "Java, put back for the app in front"
        _ = java.bringToFront()
        guard Run.taps.launch(mode: "direct", delivery: delivery, client: java.pid, directory: directory) else {
            Report.expect("\(label): the key taps start", false, Run.taps.lines().joined(separator: " | "))
            continue
        }
        for (key, code) in [(tabKey, 9), (spaceKey, 32)] {
            seen = hold("\(keyName(key)) over the Java window (\(label))", pointer: Run.over, keys: { commandThen(key) })
            let pressed = java.java("pressed", code), released = java.java("released", code)
            let lines = java.sinceMark
            let metaFirst = lines.firstIndex { $0.contains(" dispatcher pressed code=157 ") }.flatMap { meta in lines.firstIndex { $0.contains(" dispatcher pressed code=\(code) ") }.map { meta < $0 } }
            Report.expect("\(label): Java is given \(keyName(key)), press and release, with ⌘ shown as held",
                          pressed.count == 1 && released.count == 1 && pressed.allSatisfy { $0.contains("meta=true") } && !seen.thisMacActed,
                          "pressed \(pressed.count), released \(released.count), \(pressed.first ?? "no press"); \(seen.what)")
            Report.notice("\(label): \(keyName(key))", "listener got the press: \(lines.contains { $0.contains(" listener pressed code=\(code) ") }), the release: \(lines.contains { $0.contains(" listener released code=\(code) ") }); ⌘ reached Java before the key: \(metaFirst.map { String($0) } ?? "not seen"); release shows ⌘ held: \(released.first?.contains("meta=true") ?? false)")
        }
        // Three Tabs in one hold, and Q held back.
        seen = hold("⌘Tab Tab Tab, then Q, over the Java window (\(label))", pointer: Run.over, keys: {
            Keyboard.post(commandKey, down: true, flags: .maskCommand); pause(0.06)
            for _ in 0..<3 { Keyboard.tap(tabKey, flags: .maskCommand) }
            Keyboard.tap(qKey, flags: .maskCommand)
        })
        Report.expect("\(label): three Tabs in one hold reach Java, and Q does not",
                      java.java("pressed", 9).count == 3 && java.java("released", 9).count == 3 && java.java("pressed", 81).isEmpty && java.isRunning && !seen.thisMacActed,
                      "Tab pressed \(java.java("pressed", 9).count), released \(java.java("released", 9).count), Q pressed \(java.java("pressed", 81).count), Java running \(java.isRunning); \(seen.what)")
        seen = hold("⌘Tab beside the Java window (\(label))", pointer: CGPoint(x: max(30, window.bounds.maxX + 60), y: window.bounds.midY), keys: { commandThen(tabKey) })
        Report.expect("\(label): beside the window ⌘Tab stays on this Mac", java.java("pressed", 9).isEmpty && seen.switcher, "Tab pressed at Java \(java.java("pressed", 9).count); \(seen.what)")
        Run.taps.stop()
    }
}

// A check that hangs must not hold the machine.
DispatchQueue.global().asyncAfter(deadline: .now() + 1200) {
    print("gave up after twenty minutes")
    for (title, text) in Report.notices { print("NOTICE \(title) :: \(text)") }
    for failure in Report.failures { print("FAILED \(failure)") }
    exit(3)
}

let arguments = CommandLine.arguments
if arguments.count >= 3, arguments[1] == "receiver" {
    runReceiver(logPath: arguments[2])
} else if arguments.count >= 6, arguments[1] == "taps" {
    runTaps(mode: arguments[2], delivery: KeyEventTap.Delivery(rawValue: arguments[3]) ?? .process, logPath: arguments[4], client: pid_t(arguments[5]) ?? 0)
} else if arguments.count >= 2, arguments[1] == "driver" {
    runDriver()
    Run.taps.stop()
    Run.receiver.stop()
    print("\n=== Summary")
    for (title, text) in Report.notices { print("NOTICE \(title) :: \(text)") }
    for failure in Report.failures { print("FAILED \(failure)") }
    print("RESULT \(Report.passes) passed, \(Report.failures.count) failed")
    exit(Report.failures.isEmpty ? 0 : 1)
} else {
    print("usage: \(arguments[0]) driver | receiver <log file> | taps <controller|direct> <process|front> <log file> <client pid>")
    exit(2)
}
