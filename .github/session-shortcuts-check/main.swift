// Temporary check, not part of the app. Measures on a real Mac the things the ⌘Space / ⌘Tab feature rests on:
// where a key tap has to sit to get a shortcut before macOS acts on it, whether a key handed to another app's
// process arrives there, and how fast a tap can be switched on when Command goes down.
//
// One copy of this program is the "session app" the keys are handed to (receiver). The other presses the keys
// the way a keyboard would and reports what macOS and the receiver did (driver).
import AppKit
import ApplicationServices
import Carbon
import CoreGraphics

setvbuf(stdout, nil, _IOLBF, 0)

let marker: Int64 = 0x5370_4274_4B65_7973
let tabKey: CGKeyCode = 48, spaceKey: CGKeyCode = 49, commandKey: CGKeyCode = 55, escapeKey: CGKeyCode = 53

func stamp() -> String { String(format: "%.3f", ProcessInfo.processInfo.systemUptime) }
func nowNanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

// MARK: - Receiver: stands in for the session app

final class Recorder {
    private let handle: FileHandle
    init(path: String) {
        FileManager.default.createFile(atPath: path, contents: nil)
        handle = FileHandle(forWritingAtPath: path)!
    }
    func note(_ text: String) {
        handle.seekToEndOfFile()
        handle.write((stamp() + " " + text + "\n").data(using: .utf8)!)
        handle.synchronizeFile()
    }
}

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
}

func runReceiver(logPath: String) {
    let recorder = Recorder(path: logPath)
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let window = NSWindow(contentRect: NSRect(x: 300, y: 300, width: 700, height: 500),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.title = "session shortcuts check"
    window.collectionBehavior = [.fullScreenPrimary]
    let view = KeyView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
    view.recorder = recorder
    window.contentView = view
    let center = NotificationCenter.default
    var tokens: [NSObjectProtocol] = []
    tokens.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in recorder.note("state app active") })
    tokens.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in recorder.note("state app inactive") })
    tokens.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { _ in recorder.note("state window key") })
    tokens.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { _ in recorder.note("state window not key") })
    tokens.append(center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { _ in recorder.note("state full screen entered") })
    tokens.append(center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { _ in recorder.note("state full screen left") })
    let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
        recorder.note("app " + describe(event))
        return event
    }
    // SIGUSR1: come to the front again. SIGUSR2: Secure Input on, then off. SIGWINCH: into full screen, and out.
    signal(SIGWINCH, SIG_IGN)
    let full = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .main)
    full.setEventHandler {
        recorder.note("state full screen asked")
        window.toggleFullScreen(nil)
    }
    full.resume()
    signal(SIGUSR1, SIG_IGN)
    let again = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    again.setEventHandler {
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    again.resume()
    signal(SIGUSR2, SIG_IGN)
    let state = ReceiverState()
    let secure = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
    secure.setEventHandler {
        state.secure.toggle()
        if state.secure { EnableSecureEventInput() } else { DisableSecureEventInput() }
        recorder.note("state secure input asked \(state.secure ? "on" : "off"), the system says \(IsSecureEventInputEnabled() ? "on" : "off")")
    }
    secure.resume()
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(view)
    app.activate(ignoringOtherApps: true)
    recorder.note("ready pid=\(getpid())")
    withExtendedLifetime((tokens, monitor, again, secure, full)) { app.run() }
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

final class Notes {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ text: String) { lock.lock(); items.append(text); lock.unlock() }
    func take() -> [String] { lock.lock(); defer { items = []; lock.unlock() }; return items }
}

enum Report {
    static var notices: [(String, String)] = []
    static func notice(_ title: String, _ text: String) {
        notices.append((title, text))
        print("  >> \(title): \(text)")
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

/// Who accessibility says has the keyboard: the focused application, and the owner of the focused element.
func accessibilityFocus() -> (app: String, element: String) {
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.5)
    func owner(_ attribute: String) -> String {
        var value: AnyObject?
        let err = AXUIElementCopyAttributeValue(system, attribute as CFString, &value)
        guard err == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return "none (error \(err.rawValue))" }
        var pid: pid_t = 0
        AXUIElementGetPid(value as! AXUIElement, &pid)
        return "\(name(ofPID: pid)) pid \(pid)"
    }
    return (owner(kAXFocusedApplicationAttribute as String), owner(kAXFocusedUIElementAttribute as String))
}

/// The same question a few times over, with how long each answer took, and what one app says about itself.
func accessibilityFocusPatiently(app pid: pid_t) -> String {
    var tries: [String] = []
    for _ in 0..<3 {
        let start = nowNanos()
        let focus = accessibilityFocus()
        tries.append("\(focus.app) in \((nowNanos() - start) / 1_000_000)ms")
        if !focus.app.hasPrefix("none") { break }
        pause(0.4)
    }
    let element = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(element, 0.5)
    var value: AnyObject?
    let start = nowNanos()
    let err = AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &value)
    var title = "error \(err.rawValue)"
    if err == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
        var name: AnyObject?
        AXUIElementCopyAttributeValue(value as! AXUIElement, kAXTitleAttribute as CFString, &name)
        title = "\"\(name as? String ?? "?")\""
    }
    return "system-wide: \(tries.joined(separator: ", ")); asked of the app itself, its focused window: \(title) in \((nowNanos() - start) / 1_000_000)ms"
}

/// Every event tap on this Mac, as Quartz lists them.
func tapList() -> [String] {
    var count: UInt32 = 0
    guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return [] }
    var list = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
    guard CGGetEventTapList(count, &list, &count) == .success else { return [] }
    return list.prefix(Int(count)).map { t in
        "tap id=\(t.eventTapID) at=\(t.tapPoint.rawValue) options=\(t.options.rawValue) mask=0x\(String(t.eventsOfInterest, radix: 16)) by \(name(ofPID: t.tappingProcess)) pid \(t.tappingProcess) enabled=\(t.enabled) avg=\(Int(t.avgUsecLatency))us max=\(Int(t.maxUsecLatency))us"
    }
}

/// AppKit's own answer to "which window would a click here go to" (all apps, see-through windows left out).
func cocoaPoint(_ p: CGPoint) -> NSPoint { NSPoint(x: p.x, y: CGDisplayBounds(CGMainDisplayID()).height - p.y) }
func windowHit(at p: CGPoint) -> Int { NSWindow.windowNumber(at: cocoaPoint(p), belowWindowWithWindowNumber: 0) }

typealias HitFunction = @convention(c) (AnyClass, Selector, CGPoint, Int) -> Int
/// The same question asked through the Objective-C runtime, so it can be put from another thread.
func windowHitOffMainThread(at p: CGPoint) -> Int? {
    guard let cls: AnyClass = NSClassFromString("NSWindow") else { return nil }
    let selector = NSSelectorFromString("windowNumberAtPoint:belowWindowWithWindowNumber:")
    guard let method = class_getClassMethod(cls, selector) else { return nil }
    let function = unsafeBitCast(method_getImplementation(method), to: HitFunction.self)
    let point = cocoaPoint(p)
    let done = DispatchSemaphore(value: 0)
    var answer: Int?
    let thread = Thread {
        answer = function(cls, selector, point, 0)
        done.signal()
    }
    thread.start()
    return done.wait(timeout: .now() + 2) == .success ? answer : nil
}

func describeWindow(_ number: Int, in list: [Win]) -> String {
    guard number != 0 else { return "no window" }
    return list.first { $0.number == number }?.text ?? "#\(number) (not in the window list)"
}

enum Keyboard {
    static let source = CGEventSource(stateID: .hidSystemState)
    /// One key event, entered where the keyboard's own events enter.
    static func post(_ key: CGKeyCode, down: Bool, flags: CGEventFlags, repeating: Bool = false) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { print("  (could not make a key event)"); return }
        event.flags = flags
        if repeating { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        event.post(tap: .cghidEventTap)
    }
    static func tap(_ key: CGKeyCode, flags: CGEventFlags) {
        post(key, down: true, flags: flags); pause(0.06)
        post(key, down: false, flags: flags); pause(0.06)
    }
}

// MARK: - A key tap of the check's own

final class ProbeTap {
    /// True takes the event out of the stream.
    typealias Handler = (CGEventType, CGEvent) -> Bool
    let label: String
    fileprivate let handler: Handler
    fileprivate var switchedOffBySystem = 0
    fileprivate var timeouts = 0
    private var port: CFMachPort?
    private var loop: CFRunLoop?
    private let ready = DispatchSemaphore(value: 0)

    init(label: String, handler: @escaping Handler) { self.label = label; self.handler = handler }

    func start(at location: CGEventTapLocation, options: CGEventTapOptions, mask: CGEventMask, enabled: Bool) -> Bool {
        guard let port = CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: options, eventsOfInterest: mask,
                                           callback: probeTapCallback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        CGEvent.tapEnable(tap: port, enable: false)
        self.port = port
        let thread = Thread { [self] in
            let source = CFMachPortCreateRunLoopSource(nil, port, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            self.loop = CFRunLoopGetCurrent()
            if enabled { CGEvent.tapEnable(tap: port, enable: true) }
            self.ready.signal()
            CFRunLoopRun()
        }
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return true
    }

    func enable(_ on: Bool) { if let port { CGEvent.tapEnable(tap: port, enable: on) } }
    var isEnabled: Bool { port.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }
    var timesSwitchedOffBySystem: Int { switchedOffBySystem }
    /// "3 (0 of them for answering too slowly)"
    var switchOffs: String { "\(switchedOffBySystem) (\(timeouts) of them for answering too slowly)" }

    func stop() {
        guard let port else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        if let loop {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
            CFRunLoopWakeUp(loop)
        }
        CFMachPortInvalidate(port)
        self.port = nil
    }
}

private func probeTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<ProbeTap>.fromOpaque(userInfo).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        tap.switchedOffBySystem += 1
        if type == .tapDisabledByTimeout { tap.timeouts += 1 }
        return Unmanaged.passUnretained(event)
    }
    return tap.handler(type, event) ? nil : Unmanaged.passUnretained(event)
}

func mask(_ types: CGEventType...) -> CGEventMask { types.reduce(0) { $0 | (CGEventMask(1) << $1.rawValue) } }

func kindName(_ type: CGEventType) -> String {
    switch type {
    case .keyDown: return "keyDown"
    case .keyUp: return "keyUp"
    case .flagsChanged: return "flagsChanged"
    default: return "type\(type.rawValue)"
    }
}

func seenLine(_ type: CGEventType, _ event: CGEvent) -> String {
    let age = Double(Int64(bitPattern: nowNanos() &- event.timestamp)) / 1_000_000
    return "\(kindName(type)) key=\(event.getIntegerValueField(.keyboardEventKeycode)) flags=0x\(String(event.flags.rawValue, radix: 16)) from-pid=\(event.getIntegerValueField(.eventSourceUnixProcessID)) repeat=\(event.getIntegerValueField(.keyboardEventAutorepeat)) age=\(String(format: "%.2f", age))ms"
}

enum Delivery { case toProcess, annotatedSession }

/// Takes ⌘Tab and ⌘Space (and the releases of Tab and Space) out of the stream and hands them to `pid`.
func redirecting(to pid: pid_t, how: Delivery, notes: Notes) -> ProbeTap.Handler {
    return { type, event in
        notes.add("key tap saw " + seenLine(type, event))
        guard type == .keyDown || type == .keyUp else { return false }
        let key = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        guard key == tabKey || key == spaceKey else { return false }
        if event.getIntegerValueField(.eventSourceUserData) == marker { return false }
        if type == .keyDown, !event.flags.contains(.maskCommand) { return false }
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        switch how {
        case .toProcess: event.postToPid(pid)
        case .annotatedSession: event.post(tap: .cgAnnotatedSessionEventTap)
        }
        return true
    }
}

// MARK: - Driver: the receiver and one chord

final class Receiver {
    private var process = Process()
    private var logPath = ""
    private var generation = 0
    var pid: pid_t { process.processIdentifier }

    func lines() -> [String] {
        ((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func launch() -> Bool {
        generation += 1
        logPath = NSTemporaryDirectory() + "session-shortcuts-receiver-\(getpid())-\(generation).log"
        try? FileManager.default.removeItem(atPath: logPath)
        process = Process()
        process.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        process.arguments = ["receiver", logPath]
        do { try process.run() } catch { print("  could not start the receiver: \(error)"); return false }
        var waited = 0
        while waited < 100, !lines().contains(where: { $0.contains(" ready ") }) { pause(0.1); waited += 1 }
        return lines().contains { $0.contains(" ready ") }
    }

    /// Makes it the app in front (starting it first if need be). False when it never got there.
    func bringToFront() -> Bool {
        if !process.isRunning, !launch() { return false }
        if frontApp().pid == pid { return true }
        for attempt in 0..<24 {
            switch attempt % 4 {
            case 0: kill(pid, SIGUSR1)
            case 1: NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
            case 2: _ = shell("/usr/bin/osascript", ["-e", "tell application \"System Events\" to set frontmost of (first process whose unix id is \(pid)) to true"])
            default: break
            }
            pause(0.25)
            if frontApp().pid == pid { pause(0.3); return true }
        }
        return false
    }

    func toggleSecureInput() { kill(pid, SIGUSR2); pause(0.4) }

    /// The middle of its window, in the coordinates the pointer uses.
    func windowCentre() -> CGPoint? {
        windows().first { $0.pid == pid && $0.layer == 0 && $0.bounds.width > 100 }.map { CGPoint(x: $0.bounds.midX, y: $0.bounds.midY) }
    }

    func stop() {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
    }
}

struct Seen {
    var inFront = false
    var fronts = ""
    var switchedAway = false
    var newHeld: [String] = []
    var newAfter: [String] = []
    var log: [String] = []
    var tapNotes: [String] = []

    var dock: Bool { newHeld.contains { $0.hasPrefix("Dock ") } }
    /// What appeared that is neither the app switcher nor an ordinary window: Spotlight, under whatever name.
    var panels: [String] { Array(Set(newHeld + newAfter)).filter { !$0.hasPrefix("Dock ") && !$0.contains(" layer=0 ") }.sorted() }
    var spotlight: Bool { !panels.isEmpty }
    var panelOwners: Set<String> { Set(panels.compactMap { $0.components(separatedBy: " layer=").first }) }
    func thisMacActed(_ key: CGKeyCode) -> Bool { key == spaceKey ? spotlight : (dock || switchedAway) }
    func got(_ kind: String, _ key: CGKeyCode) -> Bool { log.contains { $0.contains(" app \(kind) key=\(key) ") && $0.contains("handed-over=yes") } }
    func viewGot(_ kind: String, _ key: CGKeyCode) -> Bool { log.contains { $0.contains(" view \(kind) key=\(key) ") && $0.contains("handed-over=yes") } }
    func equivalentGot(_ key: CGKeyCode) -> Bool { log.contains { $0.contains(" view performKeyEquivalent keyDown key=\(key) ") && $0.contains("handed-over=yes") } }
    func ordinary(_ kind: String, _ key: CGKeyCode) -> Bool { log.contains { $0.contains(" app \(kind) key=\(key) ") && $0.contains("handed-over=no") } }
    func tapSaw(_ kind: String, _ key: CGKeyCode) -> Bool { tapNotes.contains { $0.contains("saw \(kind) key=\(key) ") } }

    /// One line for the summary.
    func summary(_ key: CGKeyCode) -> String {
        "tap-saw-press=\(tapSaw("keyDown", key)) this-Mac-acted=\(thisMacActed(key)) receiver-press=\(got("keyDown", key)) receiver-release=\(got("keyUp", key)) view-press=\(viewGot("keyDown", key)) view-release=\(viewGot("keyUp", key)) key-equivalent=\(equivalentGot(key))"
    }
}

enum Run {
    static var number = 0
    static let receiver = Receiver()
}

/// `keys` presses what the trial is about, starting with Command, and returns with Command still down. The screen
/// is looked at while Command is held and after it is let go. `open` runs before anything is tidied away.
func chord(_ title: String, notes: Notes? = nil, keys: () -> Void, open: ((Seen) -> Void)? = nil) -> Seen {
    Run.number += 1
    print("\n=== \(Run.number). \(title)")
    var seen = Seen()
    let receiver = Run.receiver
    seen.inFront = receiver.bringToFront()
    if !seen.inFront { print("  the receiver did not come to the front (in front: \(frontApp().name))") }
    _ = notes?.take()
    let before = windowCounts()
    let front0 = frontApp()
    let mark = receiver.lines().count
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
    seen.log = Array(receiver.lines().dropFirst(mark))
    seen.tapNotes = notes?.take() ?? []
    seen.fronts = "\(front0.name) -> \(front1.name) (Command held) -> \(front2.name) (released)"
    print("  app in front: \(seen.fronts)")
    print("  new on screen while Command was held: \(seen.newHeld.isEmpty ? "nothing" : seen.newHeld.joined(separator: "; "))")
    print("  new on screen afterwards: \(seen.newAfter.isEmpty ? "nothing" : seen.newAfter.joined(separator: "; "))")
    if notes != nil {
        print("  the taps saw:")
        for line in seen.tapNotes { print("    " + line) }
        if seen.tapNotes.isEmpty { print("    (nothing)") }
    }
    print("  the receiver saw:")
    for line in seen.log { print("    " + line) }
    if seen.log.isEmpty { print("    (nothing)") }
    open?(seen)
    // Put the screen back: close Spotlight if it opened.
    if seen.spotlight { closePanels(of: seen.panelOwners) }
    return seen
}

/// The panels of these owners that are on screen (menu-bar items are left out by their height).
func panels(of owners: Set<String>) -> [Win] {
    windows().filter { owners.contains($0.owner) && $0.layer > 0 && $0.alpha > 0.01 && $0.bounds.height > 40 }
}

func click(at point: CGPoint) {
    let source = CGEventSource(stateID: .hidSystemState)
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        pause(0.08)
    }
}

/// Closes Spotlight (Escape, then a click in the receiver's window if it is still there).
func closePanels(of owners: Set<String>) {
    Keyboard.tap(escapeKey, flags: [])
    Keyboard.tap(escapeKey, flags: [])
    pause(0.6)
    if !panels(of: owners).isEmpty, let centre = Run.receiver.windowCentre() {
        click(at: centre)
        pause(0.6)
    }
    let left = panels(of: owners)
    if !left.isEmpty { print("  (still on screen: \(left.map(\.text).joined(separator: "; ")))") }
}

func commandThen(_ key: CGKeyCode, afterMicroseconds delay: useconds_t = 60_000) {
    Keyboard.post(commandKey, down: true, flags: .maskCommand)
    if delay > 0 { usleep(delay) }
    Keyboard.post(key, down: true, flags: .maskCommand)
    pause(0.06)
    Keyboard.post(key, down: false, flags: .maskCommand)
    pause(0.06)
}

func locationName(_ location: CGEventTapLocation) -> String {
    switch location {
    case .cghidEventTap: return "HID"
    case .cgSessionEventTap: return "session"
    case .cgAnnotatedSessionEventTap: return "annotated session"
    @unknown default: return "?"
    }
}

// MARK: - Driver: the experiments

func runDriver() {
    let receiver = Run.receiver
    print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("accessibility trusted: \(AXIsProcessTrusted())  may post events: \(CGPreflightPostEventAccess())  may listen to events: \(CGPreflightListenEventAccess())  screen capture: \(CGPreflightScreenCaptureAccess())")
    // Something to switch to with ⌘Tab.
    _ = shell("/usr/bin/open", ["-a", "TextEdit"])
    pause(3)
    let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map { $0.localizedName ?? "?" }
    print("apps running: \(apps.joined(separator: ", "))   in front: \(frontApp().name)")
    _ = receiver.bringToFront()

    // --- The desktop as it is: windows, taps, who has the keyboard.
    print("\n=== The desktop with the receiver in front")
    let idle = windows()
    for w in idle.prefix(70) { print("  " + w.text) }
    let floating = idle.filter { $0.layer != 0 && $0.alpha > 0.01 && $0.pid != receiver.pid }
    let display = CGDisplayBounds(CGMainDisplayID())
    print("  main display: \(Int(display.width))x\(Int(display.height))")
    let taps = tapList()
    for t in taps { print("  " + t) }
    let focus0 = accessibilityFocus()
    print("  accessibility: focused application = \(focus0.app); focused element belongs to \(focus0.element)")
    let patient = accessibilityFocusPatiently(app: receiver.pid)
    print("  accessibility, asked again: \(patient)")
    Keyboard.post(commandKey, down: true, flags: .maskCommand)
    pause(0.1)
    let hidHeld = CGEventSource.flagsState(.hidSystemState).contains(.maskCommand)
    let sessionHeld = CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand)
    let keyHeld = CGEventSource.keyState(.hidSystemState, key: commandKey)
    Keyboard.post(commandKey, down: false, flags: [])
    pause(0.2)
    Report.notice("environment", "macOS \(ProcessInfo.processInfo.operatingSystemVersionString); trusted=\(AXIsProcessTrusted()) post=\(CGPreflightPostEventAccess()) listen=\(CGPreflightListenEventAccess()); receiver in front=\(frontApp().pid == receiver.pid); AX focused app=\(focus0.app), element of \(focus0.element); a posted Command shows as held: hardware flags=\(hidHeld) hardware key=\(keyHeld) session flags=\(sessionHeld); taps of others=\(taps.count)")
    Report.notice("accessibility focus", patient)
    Report.notice("windows above the ordinary ones", floating.prefix(14).map { "\($0.owner) L\($0.layer) \(Int($0.bounds.width))x\(Int($0.bounds.height))@\(Int($0.bounds.minX)),\(Int($0.bounds.minY)) a=\(String(format: "%.1f", $0.alpha))" }.joined(separator: "; ") + " | display \(Int(display.width))x\(Int(display.height))")

    // --- Without any tap: does this Mac act on the shortcuts at all here? (Otherwise nothing below proves anything.)
    let tabControl = chord("⌘Tab, no tap", keys: { commandThen(tabKey) })
    var spotlightFacts = "not open"
    let spaceControl = chord("⌘Space, no tap", keys: { commandThen(spaceKey) }, open: { seen in
        guard seen.spotlight else { return }
        let open = panels(of: seen.panelOwners)
        for w in open { print("  panel: " + w.text) }
        let focus = accessibilityFocusPatiently(app: Run.receiver.pid)
        spotlightFacts = "app in front=\(frontApp().name); panels: \(open.map { "\($0.owner) L\($0.layer) \(Int($0.bounds.width))x\(Int($0.bounds.height))@\(Int($0.bounds.minX)),\(Int($0.bounds.minY))" }.joined(separator: ", ")); accessibility \(focus)"
        print("  with Spotlight open: \(spotlightFacts)")
    })
    Report.notice("no tap (control)", "⌘Tab: switcher window=\(tabControl.dock) app switched=\(tabControl.switchedAway) [\(tabControl.fronts)] new: \(tabControl.newHeld.joined(separator: ", ")) | ⌘Space: Spotlight=\(spaceControl.spotlight) new: \((spaceControl.newHeld + spaceControl.newAfter).joined(separator: ", ")) | receiver saw ⌘Tab itself=\(tabControl.ordinary("keyDown", tabKey)) ⌘Space itself=\(spaceControl.ordinary("keyDown", spaceKey))")
    Report.notice("this Mac's Spotlight open", spotlightFacts)

    // --- One active tap, always on: is it ahead of macOS, and does the key arrive in the receiver's process?
    for location in [CGEventTapLocation.cgSessionEventTap, .cghidEventTap] {
        let notes = Notes()
        let inFront = receiver.bringToFront()
        let tap = ProbeTap(label: "keys", handler: redirecting(to: receiver.pid, how: .toProcess, notes: notes))
        guard inFront, tap.start(at: location, options: .defaultTap, mask: mask(.keyDown, .keyUp), enabled: true) else {
            Report.notice("active tap at \(locationName(location))", "could not be made")
            continue
        }
        if location == .cgSessionEventTap { for t in tapList() { print("  " + t) } }
        let viaTab = chord("⌘Tab, active tap at \(locationName(location)), handed to the receiver's process", notes: notes, keys: { commandThen(tabKey) })
        let viaSpace = chord("⌘Space, active tap at \(locationName(location)), handed to the receiver's process", notes: notes, keys: { commandThen(spaceKey) })
        let offs = tap.switchOffs
        tap.stop()
        Report.notice("active tap at \(locationName(location))", "⌘Tab: \(viaTab.summary(tabKey)) | ⌘Space: \(viaSpace.summary(spaceKey)) | told it was switched off \(offs); this check switched it off once itself, when it made it")
    }

    // --- The same, but the key is put back in after the system's own shortcut handling instead.
    do {
        let notes = Notes()
        let inFront = receiver.bringToFront()
        let tap = ProbeTap(label: "keys", handler: redirecting(to: receiver.pid, how: .annotatedSession, notes: notes))
        if inFront, tap.start(at: .cghidEventTap, options: .defaultTap, mask: mask(.keyDown, .keyUp), enabled: true) {
            let viaTab = chord("⌘Tab, active tap at HID, posted again for the app in front", notes: notes, keys: { commandThen(tabKey) })
            let viaSpace = chord("⌘Space, active tap at HID, posted again for the app in front", notes: notes, keys: { commandThen(spaceKey) })
            tap.stop()
            Report.notice("active tap at HID then posted for the app in front", "⌘Tab: \(viaTab.summary(tabKey)) | ⌘Space: \(viaSpace.summary(spaceKey))")
        } else {
            Report.notice("active tap at HID then posted for the app in front", "could not be made")
        }
    }

    // --- A watching tap that only sees modifier keys switches the active tap on when Command goes down.
    //     How soon after Command may the key come and still be caught?
    for location in [CGEventTapLocation.cgSessionEventTap, .cghidEventTap] {
        for watcherOptions in [CGEventTapOptions.listenOnly, .defaultTap] {
            let how = watcherOptions == .listenOnly ? "listening" : "active"
            let title = "\(how) watcher + key tap at \(locationName(location))"
            let notes = Notes()
            let inFront = receiver.bringToFront()
            let keys = ProbeTap(label: "keys", handler: redirecting(to: receiver.pid, how: .toProcess, notes: notes))
            var commandDown = false
            let watcher = ProbeTap(label: "watcher") { type, event in
                guard type == .flagsChanged else { return false }
                let down = event.flags.contains(.maskCommand)
                guard down != commandDown else { return false }
                commandDown = down
                let age = Double(Int64(bitPattern: nowNanos() &- event.timestamp)) / 1_000_000
                let start = nowNanos()
                keys.enable(down)
                let took = Double(nowNanos() - start) / 1_000
                notes.add("watcher: Command \(down ? "down" : "up") seen \(String(format: "%.2f", age))ms after it happened; key tap switched \(down ? "on" : "off") in \(String(format: "%.0f", took))us")
                return false
            }
            guard inFront,
                  keys.start(at: location, options: .defaultTap, mask: mask(.keyDown, .keyUp), enabled: false),
                  watcher.start(at: location, options: watcherOptions, mask: mask(.flagsChanged), enabled: true) else {
                keys.stop(); watcher.stop()
                Report.notice(title, "could not be made")
                continue
            }
            var results: [String] = []
            // The listening watcher is the plan; the active one is only the fallback, so it gets fewer trials.
            let delays: [useconds_t] = watcherOptions == .listenOnly ? [100_000, 30_000, 10_000, 3_000, 1_000, 0] : [30_000, 3_000]
            for delay in delays {
                let seen = chord("⌘Tab \(delay / 1000) ms after Command, \(title)", notes: notes, keys: { commandThen(tabKey, afterMicroseconds: delay) })
                let caught = seen.got("keyDown", tabKey), local = seen.thisMacActed(tabKey)
                results.append("\(delay / 1000)ms=\(caught && !local ? "caught" : (caught && local ? "BOTH" : (local ? "missed" : "lost")))")
            }
            let space = chord("⌘Space 30 ms after Command, \(title)", notes: notes, keys: { commandThen(spaceKey, afterMicroseconds: 30_000) })
            results.append("⌘Space 30ms=\(space.got("keyDown", spaceKey) && !space.thisMacActed(spaceKey) ? "caught" : (space.thisMacActed(spaceKey) ? "missed-or-both" : "lost"))")
            // An ordinary key typed without Command must never reach the key tap.
            _ = notes.take()
            Keyboard.tap(40, flags: [])
            pause(0.3)
            let plain = notes.take().filter { $0.contains("key tap saw") }
            results.append("plain key seen by key tap=\(!plain.isEmpty)")
            results.append("key tap on afterwards=\(keys.isEnabled)")
            let offs = "key tap \(keys.switchOffs), watcher \(watcher.switchOffs)"
            keys.stop(); watcher.stop()
            Report.notice(title, results.joined(separator: " ") + " | told it was switched off: \(offs); this check switched the key tap off \(delays.count + 2) times itself and the watcher once")
        }
    }

    // --- Secure Input (a password field somewhere has the keyboard): what does a tap still see?
    do {
        _ = receiver.bringToFront()
        var lines: [String] = []
        for location in [CGEventTapLocation.cgSessionEventTap, .cghidEventTap] {
            let notes = Notes()
            let watcher = ProbeTap(label: "observer") { type, event in notes.add("saw " + seenLine(type, event)); return false }
            guard watcher.start(at: location, options: .listenOnly, mask: mask(.keyDown, .keyUp, .flagsChanged), enabled: true) else { lines.append("\(locationName(location)): no tap"); continue }
            receiver.toggleSecureInput()
            let on = IsSecureEventInputEnabled()
            Keyboard.post(commandKey, down: true, flags: .maskCommand); pause(0.06)
            Keyboard.tap(40, flags: .maskCommand)
            Keyboard.post(commandKey, down: false, flags: []); pause(0.3)
            let during = notes.take()
            receiver.toggleSecureInput()
            Keyboard.post(commandKey, down: true, flags: .maskCommand); pause(0.06)
            Keyboard.tap(40, flags: .maskCommand)
            Keyboard.post(commandKey, down: false, flags: []); pause(0.3)
            let afterwards = notes.take()
            watcher.stop()
            func count(_ list: [String], _ kind: String) -> Int { list.filter { $0.contains("saw \(kind) ") }.count }
            lines.append("\(locationName(location)): Secure Input on=\(on): keyDown \(count(during, "keyDown")) flagsChanged \(count(during, "flagsChanged")); off again: keyDown \(count(afterwards, "keyDown")) flagsChanged \(count(afterwards, "flagsChanged"))")
        }
        print("\n=== Secure Input")
        Report.notice("Secure Input", lines.joined(separator: " | "))
    }

    // --- Which window a click would go to. Asked first as this program is (it never set itself up as an app),
    //     then as an app, the way Speedy Bot would ask.
    func hits(_ points: [(String, CGPoint)]) -> String {
        let list = windows()
        return points.map { label, point in
            let number = windowHit(at: point)
            print("  \(label) at \(Int(point.x)),\(Int(point.y)): \(describeWindow(number, in: list))")
            return "\(label)=\(list.first { $0.number == number }.map { "\($0.owner) L\($0.layer)" } ?? (number == 0 ? "none" : "#\(number)"))"
        }.joined(separator: "; ")
    }
    do {
        print("\n=== Which window is under a point")
        _ = receiver.bringToFront()
        var points: [(String, CGPoint)] = [("menu bar", CGPoint(x: 200, y: 8)), ("bottom middle", CGPoint(x: display.midX, y: display.maxY - 12)),
                                           ("top right", CGPoint(x: display.maxX - 60, y: 120))]
        if let centre = receiver.windowCentre() { points.insert(("receiver", centre), at: 0) }
        print("  not set up as an app:")
        let plain = hits(points)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        pause(0.5)
        print("  set up as an app:")
        let asApp = hits(points)
        var same = "not asked"
        if let centre = receiver.windowCentre() {
            let main = windowHit(at: centre)
            print("  asking from another thread...")
            if let other = windowHitOffMainThread(at: centre) { same = other == main ? "same answer" : "different answer (\(other) vs \(main))" } else { same = "no answer" }
            print("  from another thread: \(same)")
        }
        Report.notice("window under a point", "as an app: \(asApp) | not as an app: \(plain) | from another thread: \(same) | receiver in front afterwards=\(frontApp().pid == receiver.pid)")
    }

    // --- The same question with this Mac's Spotlight open.
    do {
        var facts = "did not open"
        _ = chord("⌘Space, no tap, to ask what is under the pointer", keys: { commandThen(spaceKey) }, open: { seen in
            guard seen.spotlight, let big = panels(of: seen.panelOwners).max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }) else { return }
            var points: [(String, CGPoint)] = [("on the panel", CGPoint(x: big.bounds.midX, y: big.bounds.minY + min(30, big.bounds.height / 2)))]
            if let w = windows().first(where: { $0.pid == Run.receiver.pid && $0.layer == 0 }) {
                points.append(("receiver's corner", CGPoint(x: w.bounds.minX + 20, y: w.bounds.maxY - 20)))
            }
            facts = hits(points)
        })
        Report.notice("window under a point with Spotlight open", facts)
    }

    // --- A session in full screen: what is on screen then, and what shows up when the pointer goes to the top?
    do {
        print("\n=== The receiver in full screen")
        _ = receiver.bringToFront()
        func listing(_ title: String) -> [Win] {
            let list = windows()
            print("  \(title):")
            for w in list.prefix(40) { print("    " + w.text) }
            return list
        }
        func brief(_ list: [Win]) -> String {
            list.filter { $0.alpha > 0.01 && $0.layer >= 0 }.prefix(12).map { "\($0.owner == "measure" ? "RECEIVER" : $0.owner) L\($0.layer) \(Int($0.bounds.width))x\(Int($0.bounds.height))@\(Int($0.bounds.minX)),\(Int($0.bounds.minY))" }.joined(separator: "; ")
        }
        let mark = receiver.lines().count
        kill(receiver.pid, SIGWINCH)
        pause(4)
        let entered = receiver.lines().dropFirst(mark).contains { $0.contains("full screen entered") }
        // Park the pointer in the middle first, so the menu bar is hidden.
        let middle = CGPoint(x: display.midX, y: display.midY)
        CGWarpMouseCursorPosition(middle)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: middle, mouseButton: .left)?.post(tap: .cghidEventTap)
        pause(1.5)
        let inside = listing("in full screen, pointer in the middle")
        let insideHits = hits([("middle", middle), ("top edge", CGPoint(x: display.midX, y: 3))])
        for step in 0..<6 {
            let p = CGPoint(x: display.midX + CGFloat(step), y: 0)
            CGWarpMouseCursorPosition(p)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
            pause(0.25)
        }
        pause(1.5)
        let atTop = listing("in full screen, pointer at the top edge")
        let topHits = hits([("top edge", CGPoint(x: display.midX, y: 3)), ("middle", middle)])
        Report.notice("full screen", "entered=\(entered) app in front=\(frontApp().name) | pointer in the middle: \(brief(inside)) | under the pointer: \(insideHits)")
        Report.notice("full screen with the pointer at the top", "\(brief(atTop)) | under the pointer: \(topHits)")
        CGWarpMouseCursorPosition(middle)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: middle, mouseButton: .left)?.post(tap: .cghidEventTap)
        kill(receiver.pid, SIGWINCH)
        pause(3)
    }

    receiver.stop()
    print("\n=== Summary")
    for (title, text) in Report.notices { print("NOTICE \(title) :: \(text)") }
}

// A check that hangs must not hold the machine.
DispatchQueue.global().asyncAfter(deadline: .now() + 540) {
    print("gave up after nine minutes")
    for (title, text) in Report.notices { print("NOTICE \(title) :: \(text)") }
    exit(3)
}

let arguments = CommandLine.arguments
if arguments.count >= 3, arguments[1] == "receiver" {
    runReceiver(logPath: arguments[2])
} else if arguments.count >= 2, arguments[1] == "driver" {
    runDriver()
    exit(0)
} else {
    print("usage: \(arguments[0]) driver | receiver <log file>")
    exit(2)
}
