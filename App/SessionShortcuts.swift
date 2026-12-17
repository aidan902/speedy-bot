import AppKit
import ApplicationServices

/// Where the pointer is when a system shortcut is pressed with a session app in front.
/// `locate` and `settle` are pure, so the rule is checked on every build (--selftest).
enum SessionPointer {
    /// A window from the on-screen list: only what the rule needs.
    struct Window: Sendable {
        var id: CGWindowID = 0
        var pid: pid_t
        /// The owning app's name, as the window list gives it (in the language this Mac is set to).
        var owner = ""
        /// The file name of the program behind it. Only looked up for big windows above the ordinary level.
        var program = ""
        var layer = 0
        var alpha = 1.0
        /// CG global coordinates, like the pointer: origin at the top left of the primary display.
        var bounds: CGRect
        /// "" without the Screen Recording permission.
        var title = ""
    }

    enum Place: String, Sendable {
        /// The shortcut goes to the remote machine.
        case session = "on the session window"
        case chatWindow = "another window of the session app (Chat, Status) is in front"
        case elsewhere = "not on the session window"
        case otherApp = "on another app's window"
        /// Where the menu bar is, or comes down over a session in full screen.
        case topEdge = "at the top edge of the screen"
        /// The menu bar, a menu, the Dock, a panel, a notification.
        case covered = "on something of this Mac that lies over the session window"
        case searchOpen = "this Mac's own search is open"
        case screenshot = "a screenshot is being taken on this Mac"
        case keyboardElsewhere = "another app has the keyboard"
        case noWindow = "the session app has no session window on this desktop"
        case ended = "the session in front has ended"
    }

    /// What a ScreenConnect session window's title starts with (SessionWindows uses the same test).
    static let sessionTitle = "ScreenConnect - "
    /// The apps whose panel is this Mac's own search: Spotlight up to macOS 26, Siri from macOS 27 (measured).
    static let searchOwners: Set<String> = ["Spotlight", "Siri"]
    /// A session window's title ends in its state ("ScreenConnect - LAB-ROOM12 - Connected"). With these, nobody
    /// is listening at the other end any more, and a shortcut sent there would just be lost. Any other state
    /// counts as connected, so a title that says it in another way never switches the shortcuts off.
    static let endedStates: Set<String> = ["disconnected", "stopped"]

    /// The programs behind macOS's own screenshots (⇧⌘3, 4 and 5): the tool itself, and what draws its crosshair
    /// and its bar. The window list names the second one "Screenshot" in English (measured on macOS 15 to 27).
    static let screenshotPrograms: Set<String> = ["screencaptureui", "screencapture"]
    static let screenshotOwners: Set<String> = ["Screenshot", "screencaptureui", "screencapture"]
    /// The level of the pointer's own picture, when the system draws it as a window. Such a window is under the
    /// pointer wherever that goes (measured on macOS 15, 26 and 27: "Window Server", 17 × 23 or 32 × 32).
    static let cursorLevel = Int(CGWindowLevelForKey(.cursorWindow))

    /// What `locate` found: the place, the session window when the app in front has one that is still connected,
    /// and the window that made the place this Mac's (for the log).
    struct Located: Sendable {
        var place: Place
        var session: Window?
        var cause: Window?
    }

    private static func isScreenshotTool(_ w: Window) -> Bool {
        screenshotPrograms.contains(w.program) || screenshotOwners.contains(w.owner)
    }

    /// A window, for the log: whose it is, how high up and how big. Never its title.
    static func describe(_ w: Window) -> String {
        "\(w.owner.isEmpty ? "process \(w.pid)" : w.owner), level \(w.layer), \(Int(w.bounds.width)) × \(Int(w.bounds.height))"
    }

    static func hasEnded(_ sessionWindowTitle: String) -> Bool {
        let parts = sessionWindowTitle.components(separatedBy: " - ")
        return parts.count >= 3 && endedStates.contains(parts[parts.count - 1].lowercased())
    }

    /// A window somebody works in, as opposed to the small helper windows apps keep around.
    private static func isOrdinary(_ w: Window) -> Bool {
        w.layer == 0 && w.alpha > 0.01 && w.bounds.width >= 200 && w.bounds.height >= 120
    }

    /// What the window list says. `windows` come front to back, the way the system lists them; `displays` are
    /// the screens' frames in the same coordinates. `client` is the session app in front, `me` is Speedy Bot.
    static func locate(_ point: CGPoint, client: pid_t, in windows: [Window], displays: [CGRect], me: pid_t = 0) -> Located {
        let visible = windows.filter { $0.alpha > 0.01 && $0.bounds.width > 1 && $0.bounds.height > 1 }
        func fillsADisplay(_ w: Window) -> Bool { displays.contains { w.bounds.insetBy(dx: -1, dy: -1).contains($0) } }

        // This Mac's search panel takes the keyboard without becoming the app in front. (Its menu-bar icon is a
        // window of the same app; the height tells the two apart.)
        if let panel = visible.first(where: { searchOwners.contains($0.owner) && $0.pid != client && $0.layer > 0 && $0.bounds.height > 40 }) {
            return Located(place: .searchOpen, cause: panel)
        }
        // A screenshot is being taken (the crosshair of ⇧⌘4, the bar of ⇧⌘5): the tool lays a window over the whole
        // screen, and the pointer and the keys are its own until it is done. Space then means "pick a window".
        // (The small picture it leaves in the corner afterwards is not that.)
        if let overlay = visible.first(where: { $0.layer > 0 && $0.pid != client && isScreenshotTool($0) && fillsADisplay($0) }) {
            return Located(place: .screenshot, cause: overlay)
        }

        // The session app's frontmost real window is the one with the keyboard. Like SessionWindows: when the
        // titles can be read, a session window is one called "ScreenConnect - …" and the app's untitled helper
        // windows are skipped; when they cannot (no Screen Recording permission), the size has to do.
        let titled = visible.contains { $0.pid == client && $0.layer == 0 && $0.title.hasPrefix(sessionTitle) }
        var found: (index: Int, window: Window)?
        for (index, w) in visible.enumerated() where w.pid == client {
            // An ordinary window, or one that fills a display at whatever level (a session in full screen).
            let fullScreen = w.layer > 0 && fillsADisplay(w)
            guard fullScreen || isOrdinary(w) else { continue }
            if FocusProbe.isChatOrStatus(w.title) { return Located(place: .chatWindow, cause: w) }
            if titled, !fullScreen {
                if w.title.isEmpty { continue }
                guard w.title.hasPrefix(sessionTitle) else { return Located(place: .chatWindow, cause: w) }
            } else if w.bounds.width < 400 || w.bounds.height < 300 {
                return Located(place: .chatWindow, cause: w)
            }
            found = (index, w)
            break
        }
        guard let found else { return Located(place: .noWindow) }
        let session = found.window
        // The window stays when the session is over. The next thing anyone presses then is ⌘Tab, to get away.
        if hasEnded(session.title) { return Located(place: .ended) }
        guard session.bounds.contains(point) else { return Located(place: .elsewhere, session: session) }
        // The very top of a screen is this Mac's: the menu bar is there, or comes down there over a session in
        // full screen. It takes a moment to come down; the pointer being there is enough.
        if displays.contains(where: { $0.contains(point) && point.y < $0.minY + 2 }) { return Located(place: .topEdge, session: session) }

        // What lies in front of it, under the pointer?
        for w in visible[..<found.index] where w.bounds.contains(point) && w.pid != me {
            // The pointer's own picture, when it is a window, covers nothing.
            if w.layer >= cursorLevel { continue }
            if w.layer > 0 {
                // A window that spans a whole display is see-through: the Dock keeps one at all times, and
                // screen-sharing and recording tools add their own. The list cannot say where such a window has
                // anything in it; `settle` asks the system which window is really under the pointer.
                if fillsADisplay(w) { continue }
                return Located(place: .covered, session: session, cause: w)
            }
            if w.layer == 0, w.pid != client { return Located(place: .otherApp, session: session, cause: w) }
            // The session app's own small windows do not take the pointer away from its session window.
        }
        return Located(place: .session, session: session)
    }

    /// The list's answer, corrected by two things the list cannot know (nil: not known in time).
    /// `keyboard`: the app that has the keyboard, by Accessibility. A launcher's panel takes it without becoming
    /// the app in front, like Spotlight. `under`: the number of the window a click at the pointer would go to.
    static func settle(_ located: Located, client: pid_t, keyboard: pid_t?, under: Int?, in windows: [Window], me: pid_t = 0) -> Place {
        guard located.place == .session, let session = located.session else { return located.place }
        if let keyboard, keyboard > 0 {
            if keyboard != client { return .keyboardElsewhere }
        } else if let front = windows.first(where: { isOrdinary($0) && $0.pid != me }), front.pid != client {
            // Accessibility did not say in time. Then the window in front of all the others has to be the session
            // app's: the taps are removed when another app comes forward, but only once the main thread hears of it.
            return .keyboardElsewhere
        }
        if let under, under != 0, under != Int(session.id) {
            let hit = windows.first { Int($0.id) == under }
            // The pointer's own picture says nothing about what is under it.
            if let hit, hit.layer >= cursorLevel { return .session }
            // Another window of the session app (its toolbar strip in full screen, a helper window) still counts
            // as the session. Anything else, also a window that is too new to be in the list, is this Mac's.
            if hit?.pid != client { return .covered }
        }
        return .session
    }

    /// The windows on screen (this desktop), front to back.
    static func windowsOnScreen() -> [Window] {
        guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var programs: [pid_t: String] = [:]
        return raw.compactMap { d in
            guard let pid = d[kCGWindowOwnerPID as String] as? pid_t, let layer = d[kCGWindowLayer as String] as? Int,
                  let bd = d[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bd) else { return nil }
            // Only the screenshot tool is told by its program (its name in the list is translated), and what
            // matters of it covers a whole screen. Every Mac has a handful of windows this big up there.
            var program = ""
            if layer > 0, r.width >= 600, r.height >= 400 {
                if let known = programs[pid] {
                    program = known
                } else {
                    program = Self.program(of: pid)
                    programs[pid] = program
                }
            }
            return Window(id: (d[kCGWindowNumber as String] as? CGWindowID) ?? 0, pid: pid,
                          owner: d[kCGWindowOwnerName as String] as? String ?? "", program: program, layer: layer,
                          alpha: d[kCGWindowAlpha as String] as? Double ?? 1, bounds: r,
                          title: d[kCGWindowName as String] as? String ?? "")
        }
    }

    /// The file name of the program a process runs ("" when the system does not say).
    static func program(of pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
        let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return (path as NSString).lastPathComponent
    }

    /// The screens' frames, in the coordinates the pointer and the window list use.
    static func displays() -> [CGRect] {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success, count > 0 else { return [CGDisplayBounds(CGMainDisplayID())] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    /// An answer that another thread gives, waited for only so long.
    private final class Asked<Value: Sendable>: @unchecked Sendable {
        private let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var value: Value?

        func answer(_ value: Value) {
            lock.lock(); self.value = value; lock.unlock()
            done.signal()
        }

        func wait(until deadline: DispatchTime) -> Value? {
            guard done.wait(timeout: deadline) == .success else { return nil }
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    /// Accessibility is asked on a queue of its own: an app that does not answer must not hold a key press up.
    private static let focusQueue = DispatchQueue(label: "net.fm.speedybot.session-keys.focus", qos: .userInteractive)
    /// A question to Accessibility is still waiting for its answer.
    private static let focusPending = Pending()

    private final class Pending: @unchecked Sendable {
        private let lock = NSLock()
        private var busy = false
        /// True when nobody else is asking: the caller may, and says `done()` afterwards.
        func begin() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if busy { return false }
            busy = true
            return true
        }
        func done() { lock.lock(); busy = false; lock.unlock() }
    }

    /// The app that has the keyboard, by Accessibility. nil when Accessibility does not say.
    static func keyboardOwner() -> pid_t? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
        return pid
    }

    /// The number of the window a click at this point would go to, the way AppKit counts windows (see-through
    /// windows are left out). 0 when there is none. `skipping`: windows to look beneath (the pointer's own picture).
    @MainActor static func windowNumber(under point: CGPoint, skipping: Set<Int> = []) -> Int {
        // AppKit's screen coordinates start at the bottom left of the primary display.
        let flipped = NSPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        var number = NSWindow.windowNumber(at: flipped, belowWindowWithWindowNumber: 0)
        var tries = 0
        while number != 0, skipping.contains(number), tries < 4 {
            number = NSWindow.windowNumber(at: flipped, belowWindowWithWindowNumber: number)
            tries += 1
        }
        return number
    }

    /// How long the two second opinions are waited for, in milliseconds. Both usually answer within one or two.
    static let secondOpinionWait = 50

    /// Everything that is known when a shortcut is pressed: where the pointer is, and how that was found.
    static func look(client: pid_t) -> (place: Place, detail: String) {
        // Straight from Quartz: WindowHitTest.pointer() can fall back on NSEvent and NSScreen, which belong to the
        // main thread.
        guard let pointer = CGEvent(source: nil)?.location else { return (.elsewhere, "the pointer's place is not known") }
        let windows = windowsOnScreen()
        let located = locate(pointer, client: client, in: windows, displays: displays(), me: getpid())
        guard located.place == .session else {
            return (located.place, "window list" + (located.cause.map { ": " + describe($0) } ?? ""))
        }

        // The window list says the session. Two second opinions, asked at the same time and not waited for long.
        let deadline = DispatchTime.now() + .milliseconds(secondOpinionWait)
        let keyboard = Asked<pid_t?>()
        if focusPending.begin() {
            focusQueue.async {
                keyboard.answer(keyboardOwner())
                focusPending.done()
            }
        } else {
            keyboard.answer(nil)
        }
        let under = Asked<Int>()
        let cursors = Set(windows.filter { $0.layer >= cursorLevel }.map { Int($0.id) })
        if Thread.isMainThread {
            // Only a diagnostic run asks from here; the key taps ask from their own thread.
            MainActor.assumeIsolated { under.answer(windowNumber(under: pointer, skipping: cursors)) }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { under.answer(windowNumber(under: pointer, skipping: cursors)) }
            }
        }
        let owner = keyboard.wait(until: deadline) ?? nil
        let number = under.wait(until: deadline)
        let place = settle(located, client: client, keyboard: owner, under: number, in: windows, me: getpid())
        var keyboardText = "not known"
        if let owner { keyboardText = owner == client ? "the session app" : "pid \(owner)" }
        var underText = "not known"
        if let number {
            if number == Int(located.session?.id ?? 0) {
                underText = "the session window"
            } else if let hit = windows.first(where: { Int($0.id) == number }) {
                underText = "window \(number) (\(describe(hit)))"
            } else {
                underText = number == 0 ? "no window" : "window \(number), too new for the list"
            }
        }
        return (place, "window list; keyboard: \(keyboardText); under the pointer: \(underText)")
    }

    /// What the key tap asks, on its own thread, once per hold of Command: does this shortcut belong to the session?
    /// Takes a few milliseconds, and never more than `secondOpinionWait` of them on top of reading the window list.
    static func shortcutBelongsToSession(client: pid_t, keyCode: UInt16) -> Bool {
        let found = look(client: client)
        let name = keyCode == SystemShortcut.spotlight.keyCode ? "⌘Space" : "⌘Tab"
        SpeedyShared.log.notice("session shortcuts: \(name, privacy: .public) \(found.place == .session ? "goes to the session" : "stays on this Mac", privacy: .public) (pointer: \(found.place.rawValue, privacy: .public); \(found.detail, privacy: .public))")
        return found.place == .session
    }
}

/// ⌘Space and ⌘Tab reach the remote machine. macOS acts on both itself (Spotlight, the app switcher) before the
/// session app ever sees them, so on their own they always work on this Mac. With this on, key taps hand them to
/// the session app in front while the pointer is over its session window; anywhere else they stay with this Mac.
///
/// The taps only exist while the feature is on, Accessibility is allowed and a session app is the app in front.
/// The rest of the time no key press passes through Speedy Bot at all, and nothing of it is left in the system
/// while the permission is changed in System Settings.
@MainActor
final class SessionShortcutsController {
    /// What the window shows under the switch. nil: nothing to say.
    var onNote: ((String?) -> Void)?

    private var shortcuts: [SystemShortcut] = []
    private var paused = false
    private var tap: KeyEventTap?
    private var client: pid_t = 0
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    /// macOS refused the taps. Not asked again until the app in front, the permission or the switch changes.
    private var refused = false
    /// When macOS itself switched the taps off lately (seconds of uptime).
    private var switchOffs: [TimeInterval] = []
    /// Switched off by macOS three times within a minute: left alone until a session is next brought forward.
    private var gaveUp = false
    /// Checks in a row at which Command was down and the watcher had not noticed.
    private var unheard = 0
    /// A note that stays until what caused it changes, and one that only holds while it is true.
    private var problem: String?
    private var passing: String?
    private var shown: String?
    /// The last thing written to the log, so each state is logged once and not on every check.
    private var logged = "off"
    /// Counts the taps made, so a late word from old ones is not taken for the current ones.
    private var made = 0
    private static let needsPermission = "Needs the Accessibility permission."

    /// How a shortcut gets to the session app (see KeyEventTap.Delivery). A setting without a control: the
    /// other way is there to be tried if the ScreenConnect client ever stops taking keys the first way.
    static var delivery: KeyEventTap.Delivery {
        KeyEventTap.Delivery(rawValue: SpeedyShared.defaults.string(forKey: SpeedyShared.sessionKeyDeliveryKey) ?? "") ?? .process
    }

    /// The keys of the session app's own ⌘Q and ⌘H on the keyboard layout in use (see SessionKeyRouter.guarded).
    static func guardedKeys() -> Set<UInt16> {
        let letters: [Character] = ["q", "h"]
        return Set(letters.compactMap { LayoutKeyMap.keyCodeWithCommand(for: $0) })
    }

    /// The shortcuts that are switched on. None: the feature is off.
    func setShortcuts(_ wanted: [SystemShortcut]) {
        guard wanted != shortcuts else { return }
        shortcuts = wanted
        remove()
        refused = false
        gaveUp = false
        switchOffs = []
        problem = nil
        if wanted.isEmpty {
            for o in observers { o.center.removeObserver(o.token) }
            observers = []
        } else if observers.isEmpty {
            let workspace = NSWorkspace.shared.notificationCenter
            observers.append((workspace, workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appInFrontChanged() }
            }))
            // Posted whenever the list of apps allowed under Accessibility changes.
            let system = DistributedNotificationCenter.default()
            observers.append((system, system.addObserver(forName: Notification.Name("com.apple.accessibility.api"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.permissionMayHaveChanged() }
            }))
        }
        sync()
    }

    /// Speedy Bot's 1Password search holds the keyboard while the session stays the app in front. Every key is left
    /// alone meanwhile: a shortcut handed to the session then would reach neither the search nor the remote.
    func setPaused(_ on: Bool) {
        guard on != paused else { return }
        paused = on
        sync()
    }

    private func appInFrontChanged() {
        // A new try, so what stopped the last one no longer stands.
        if refused || gaveUp { problem = nil }
        refused = false
        gaveUp = false
        switchOffs = []
        sync()
    }

    private func permissionMayHaveChanged() {
        // Taps must not outlive the permission: taken away under live taps, it can leave the keyboard dead.
        remove()
        refused = false
        // The new state is not readable at once.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated { self?.sync() }
        }
    }

    /// Brings the key taps in line with the switches, the permission and the app in front. Cheap; called whenever
    /// one of them may have changed, and every second or two besides.
    func sync() {
        guard !shortcuts.isEmpty else {
            remove()
            passing = nil
            show("off")
            return
        }
        guard Permissions.canPostEvents || Permissions.accessibilityTrusted else {
            remove()
            refused = false
            passing = nil
            problem = Self.needsPermission
            show("waiting for the Accessibility permission")
            return
        }
        if problem == Self.needsPermission { problem = nil }
        guard !paused, let front = NSWorkspace.shared.frontmostApplication, FrontmostAppGate.isScreenConnect(front) else {
            remove()
            passing = nil
            show(nil)
            return
        }
        if tap != nil, client != front.processIdentifier { remove() }
        if tap == nil {
            guard !refused, !gaveUp else { show(nil); return }
            made += 1
            let number = made
            let new = KeyEventTap(client: front.processIdentifier, shortcuts: shortcuts, guarded: Self.guardedKeys(), delivery: Self.delivery,
                                  decide: { client, keyCode in SessionPointer.shortcutBelongsToSession(client: client, keyCode: keyCode) },
                                  report: { [weak self] why in
                                      DispatchQueue.main.async { [weak self] in
                                          MainActor.assumeIsolated { self?.switchedOff(why, taps: number) }
                                      }
                                  })
            guard let placement = new.start() else {
                refused = true
                problem = "macOS did not let Speedy Bot watch for these shortcuts. Under System Settings > Privacy & Security > Accessibility, switch Speedy Bot off and on again."
                show("macOS refused the key taps")
                return
            }
            tap = new
            client = front.processIdentifier
            unheard = 0
            problem = nil
            show("watching for the shortcuts (\(placement.rawValue)\(new.watcherOnlyListens ? "" : "; the watcher is an active tap"))")
        }
        // A watcher that never hears Command go down is not being shown the keyboard.
        unheard = tap?.check() == false ? unheard + 1 : 0
        if Permissions.secureInputActive {
            // With a password field focused somewhere (Secure Input), macOS shows the taps no key presses at all.
            passing = "A password field has the keyboard just now (Secure Input). Until it lets go, macOS hides key presses from Speedy Bot and the shortcuts stay on this Mac."
        } else if unheard >= 2 {
            passing = "macOS is not showing Speedy Bot the keyboard, so the shortcuts stay on this Mac. Check Speedy Bot under System Settings > Privacy & Security > Accessibility."
        } else {
            passing = nil
        }
        show(nil)
    }

    /// macOS switched the taps off by itself; they have removed themselves.
    private func switchedOff(_ why: KeyEventTap.SwitchOff, taps number: Int) {
        guard tap != nil, number == made else { return }
        remove()
        let now = ProcessInfo.processInfo.systemUptime
        switchOffs = switchOffs.filter { now - $0 < 60 } + [now]
        let reason = why == .tooSlow ? "an answer took too long" : "macOS wanted the keyboard"
        if switchOffs.count >= 3 {
            gaveUp = true
            problem = "macOS switched Speedy Bot's watch on the keyboard off three times within a minute, so it is left off for now. It starts again the next time you bring the session to the front."
            SpeedyShared.log.error("session shortcuts: macOS switched the key taps off three times in a minute (\(reason, privacy: .public)); left off until a session is brought forward again")
        } else {
            SpeedyShared.log.notice("session shortcuts: macOS switched the key taps off (\(reason, privacy: .public)); making new ones")
        }
        sync()
    }

    private func remove() {
        tap?.stop()
        tap = nil
        client = 0
        unheard = 0
    }

    /// Logs a change of state once, and hands the note for the window on when it changes.
    private func show(_ state: String?) {
        if let state, state != logged {
            logged = state
            SpeedyShared.log.notice("session shortcuts: \(state, privacy: .public)")
        }
        let note = passing ?? problem
        guard note != shown else { return }
        shown = note
        if let note { SpeedyShared.log.notice("session shortcuts: \(note, privacy: .public)") }
        onNote?(note)
    }
}
