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

    /// The level of the pointer's own picture, when the system draws it as a window. Such a window is under the
    /// pointer wherever that goes (measured on macOS 15, 26 and 27: "Window Server", 17 × 23 or 32 × 32).
    static let cursorLevel = Int(CGWindowLevelForKey(.cursorWindow))

    /// What `locate` found: the place; the session window, when the pointer was looked for on it (not when the
    /// search is open, a Chat window is in front, or the session has ended or has no window); and the window
    /// that made the place this Mac's (for the log).
    struct Located: Sendable {
        var place: Place
        var session: Window?
        var cause: Window?
    }

    /// A window, for the log: whose it is, how high up and how big. Never its title.
    static func describe(_ w: Window) -> String {
        "\(w.owner.isEmpty ? "process \(w.pid)" : w.owner), level \(w.layer), \(Int(w.bounds.width)) × \(Int(w.bounds.height))"
    }

    /// A web page kept as an app of its own (Safari's Add to Dock, an app installed from Chrome, Edge or Brave).
    /// Its name follows the page's title, so the ScreenConnect web page kept that way can pass for the session app
    /// by its name; a shortcut handed to it would do nothing anywhere.
    /// A Chromium browser names such an app after itself, any channel (com.google.Chrome.beta, say), then ".app.".
    static let webAppBrowsers = ["com.google.chrome", "com.microsoft.edgemac", "com.brave.browser", "org.chromium.chromium",
                                 "com.vivaldi.vivaldi", "com.operasoftware.opera"]
    static func isWebApp(bundleID: String?) -> Bool {
        let id = (bundleID ?? "").lowercased()
        if id.hasPrefix("com.apple.safari.webapp.") { return true }
        return webAppBrowsers.contains { id.hasPrefix($0 + ".") } && id.contains(".app.")
    }

    /// The app in front is a session app whose session windows the shortcuts can go to.
    @MainActor static func isSessionApp(_ app: NSRunningApplication) -> Bool {
        FrontmostAppGate.isScreenConnect(app) && !isWebApp(bundleID: app.bundleIdentifier)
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

        // This Mac's search panel takes the keyboard without becoming the app in front. Its menu-bar icon is a
        // window of the same app, as tall as the menu bar: up to about 44 points on a MacBook with a notch at its
        // densest display setting. The panel is 600 points wide and more, the icon about 30.
        if let panel = visible.first(where: { searchOwners.contains($0.owner) && $0.pid != client && $0.layer > 0 && $0.bounds.height > 40 && $0.bounds.width > 200 }) {
            return Located(place: .searchOpen, cause: panel)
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
                // screen-sharing and recording tools add their own. So does the screenshot tool, and its window
                // stays for seconds after a screenshot is over (measured on macOS 15, 26 and 27), so it says
                // nothing about a screenshot being under way. The list cannot say where such a window has
                // anything in it; `settle` asks the system which window is really under the pointer.
                if fillsADisplay(w) { continue }
                return Located(place: .covered, session: session, cause: w)
            }
            if w.layer == 0, w.pid != client { return Located(place: .otherApp, session: session, cause: w) }
            // The session app's own small windows do not take the pointer away from its session window.
        }
        return Located(place: .session, session: session)
    }

    /// The list's answer, corrected by what the list cannot know (nil: not known in time).
    /// `keyboard`: the app that has the keyboard, by Accessibility. A launcher's panel takes it without becoming
    /// the app in front, like Spotlight. `under`: the number of the window a click at the pointer would go to.
    /// `focusedTitle`: the title of the session app's window with the keyboard, by Accessibility.
    static func settle(_ located: Located, client: pid_t, keyboard: pid_t?, under: Int?, focusedTitle: String? = nil,
                       in windows: [Window], me: pid_t = 0) -> Place {
        guard let session = located.session else { return located.place }
        switch located.place {
        case .session:
            break
        case .covered, .otherApp:
            // A window in front of the session under the pointer can be see-through there: a meeting app's frame
            // round a shared window, an overlay that lets clicks through, a ring round the pointer. The list cannot
            // tell; what a click at the pointer would reach can. Only that answer makes such a place the session's:
            // the session window, or an ordinary window of the session app that is no Chat or Status window. (The
            // session app's own menus, pop-ups and panels sit above the ordinary windows and take clicks: in the way.)
            guard located.cause != nil, let under, under != 0,
                  under == Int(session.id) || windows.contains(where: { Int($0.id) == under && $0.pid == client && $0.layer == 0 && !FocusProbe.isChatOrStatus($0.title) })
            else { return located.place }
        default:
            return located.place
        }
        if let keyboard, keyboard > 0 {
            if keyboard != client { return .keyboardElsewhere }
        } else if let front = windows.first(where: { (isOrdinary($0) || $0.id == session.id) && $0.pid != me }), front.pid != client {
            // Accessibility did not say in time. Then the window in front of all the others has to be the session
            // app's: the taps are removed when another app comes forward, but only once the main thread hears of it.
            // (The session window itself counts, also one in full screen above the ordinary windows.)
            return .keyboardElsewhere
        }
        // The window list gives titles only with the Screen Recording permission; Accessibility gives the title of
        // the window with the keyboard without it. A Chat window there, or a session that has ended, is this Mac's.
        if let focusedTitle {
            if FocusProbe.isChatOrStatus(focusedTitle) { return .chatWindow }
            if hasEnded(focusedTitle) { return .ended }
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
        return raw.compactMap { d in
            guard let pid = d[kCGWindowOwnerPID as String] as? pid_t, let layer = d[kCGWindowLayer as String] as? Int,
                  let bd = d[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bd) else { return nil }
            return Window(id: (d[kCGWindowNumber as String] as? CGWindowID) ?? 0, pid: pid,
                          owner: d[kCGWindowOwnerName as String] as? String ?? "", layer: layer,
                          alpha: d[kCGWindowAlpha as String] as? Double ?? 1, bounds: r,
                          title: d[kCGWindowName as String] as? String ?? "")
        }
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

    /// The title of the app's window that has the keyboard, by Accessibility. nil when it does not say in time.
    static func focusedWindowTitle(of pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        var window: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        let element = window as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.1)
        var title: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &title) == .success else { return nil }
        return title as? String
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
        let found = lookAtSession(client: client)
        return (found.place, found.detail)
    }

    /// As `look`, and the title of the session window the pointer was looked for on ("" when not known).
    static func lookAtSession(client: pid_t) -> (place: Place, detail: String, title: String) {
        // Straight from Quartz: WindowHitTest.pointer() can fall back on NSEvent and NSScreen, which belong to the
        // main thread.
        guard let pointer = CGEvent(source: nil)?.location else { return (.elsewhere, "the pointer's place is not known", "") }
        let windows = windowsOnScreen()
        let located = locate(pointer, client: client, in: windows, displays: displays(), me: getpid())
        let listed = "window list" + (located.cause.map { ": " + describe($0) } ?? "")
        // Second opinions are asked when the list says the session, or that a window in front of it is in the way
        // (which may be see-through where the pointer is).
        let mayBeSeeThrough = (located.place == .covered || located.place == .otherApp) && located.session != nil && located.cause != nil
        guard located.place == .session || mayBeSeeThrough else { return (located.place, listed, located.session?.title ?? "") }

        // Asked at the same time and not waited for long.
        let deadline = DispatchTime.now() + .milliseconds(secondOpinionWait)
        let keyboard = Asked<pid_t?>()
        let focused = Asked<String?>()
        if focusPending.begin() {
            focusQueue.async {
                let owner = keyboardOwner()
                keyboard.answer(owner)
                focused.answer(owner == client ? focusedWindowTitle(of: client) : nil)
                focusPending.done()
            }
        } else {
            keyboard.answer(nil)
            focused.answer(nil)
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
        let title = owner == client ? (focused.wait(until: deadline) ?? nil) : nil
        let place = settle(located, client: client, keyboard: owner, under: number, focusedTitle: title, in: windows, me: getpid())
        var keyboardText = "not known"
        if let owner { keyboardText = owner == client ? "the session app" : "pid \(owner)" }
        // Never the title itself (it names the customer): only what it says.
        if let title {
            keyboardText += FocusProbe.isChatOrStatus(title) ? ", its Chat or Status window" : hasEnded(title) ? ", a session that has ended" : title.hasPrefix(sessionTitle) ? ", a session window" : ", another window"
        }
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
        // The window list's title, else the one Accessibility gave for the window with the keyboard.
        let windowTitle = located.session.map { $0.title.hasPrefix(Self.sessionTitle) ? $0.title : (title ?? $0.title) } ?? ""
        return (place, "\(listed); keyboard: \(keyboardText); under the pointer: \(underText)", windowTitle)
    }

    /// What the key taps ask at a press of ⌘ or ⌥, or of ⌘V: is the pointer on the session window, and is the machine
    /// behind it known to be Windows, or a Mac (by SessionOSBook: read off its screen, or set by the tech)?
    static func sessionUnderPointer(client: pid_t) -> (onSession: Bool, windows: Bool, mac: Bool) {
        let found = lookAtSession(client: client)
        guard found.place == .session else { return (false, false, false) }
        let os = SessionOSBook.shared.os(forTitle: found.title)
        return (true, os == .windows, os == .mac)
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
    /// ⌘V over a session types this Mac's clipboard; over Windows, holds of ⌘ and ⌥ are translated.
    private var commandV = false
    private var windowsKeys = false
    /// Types this Mac's clipboard into the session in front (⌘V). Called on the main thread.
    var onTypeClipboard: (() -> Void)?
    /// This Mac's own shortcuts that must stay here in a Windows hold (asked whenever the taps are checked).
    var localShortcuts: (() -> Set<KeyEventTap.LocalShortcut>)?
    /// The set the taps in use were made with.
    private var local: Set<KeyEventTap.LocalShortcut> = []
    private var paused = false
    private var tap: KeyEventTap?
    private var client: pid_t = 0
    /// The keys the taps in use hold back as the session app's own Quit and Hide.
    private var guarded: Set<UInt16> = []
    /// The letters' key codes the taps in use were made with.
    private var letters = WindowsKeyMap.Letters()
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
    /// Posted by `--check-session-keys`: "running" every second while it runs, "done" when it ends. Speedy Bot leaves
    /// the shortcuts to the check meanwhile: with both at it, whichever made its taps last would get the keys first.
    nonisolated static let checkNotice = Notification.Name("net.fm.speedybot.session-keys-check")
    /// When a running check was last heard from (seconds of uptime).
    private var checkHeard: TimeInterval?
    private var checkRunning: Bool {
        guard let checkHeard else { return false }
        return ProcessInfo.processInfo.systemUptime - checkHeard < 3
    }

    /// How a shortcut gets to the session app (see KeyEventTap.Delivery). A setting without a control: the
    /// other way is there to be tried if the ScreenConnect client ever stops taking keys the first way.
    static var delivery: KeyEventTap.Delivery {
        KeyEventTap.Delivery(rawValue: SpeedyShared.defaults.string(forKey: SpeedyShared.sessionKeyDeliveryKey) ?? "") ?? .process
    }

    /// The Mac key codes of Q, V, Z, Y and S on the keyboard layout in use (Windows holds, ⌘V).
    static func letters() -> WindowsKeyMap.Letters {
        func code(_ c: Character, _ fallback: UInt16) -> UInt16 { LayoutKeyMap.keyCodeWithCommand(for: c).map { UInt16($0) } ?? fallback }
        return WindowsKeyMap.Letters(q: code("q", 12), v: code("v", 9), z: code("z", 6), y: code("y", 16), s: code("s", 1))
    }

    /// The keys of the session app's own ⌘Q and ⌘H on the keyboard layout in use (see SessionKeyRouter.guarded).
    static func guardedKeys() -> Set<UInt16> {
        let letters: [Character] = ["q", "h"]
        return Set(letters.compactMap { LayoutKeyMap.keyCodeWithCommand(for: $0) })
    }

    /// The shortcuts that are switched on (⌘Space, ⌘Tab), whether ⌘V types the clipboard, and whether holds over a
    /// Windows session are translated. None of them: the feature is off.
    func setShortcuts(_ wanted: [SystemShortcut], commandV: Bool = false, windowsKeys: Bool = false) {
        guard wanted != shortcuts || commandV != self.commandV || windowsKeys != self.windowsKeys else { return }
        shortcuts = wanted
        self.commandV = commandV
        self.windowsKeys = windowsKeys
        let anything = !wanted.isEmpty || commandV || windowsKeys
        remove()
        refused = false
        gaveUp = false
        switchOffs = []
        problem = nil
        if !anything {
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
            // Posted when the tech switches keyboard layout: Q and H may sit on other keys now.
            observers.append((system, system.addObserver(forName: Notification.Name("com.apple.Carbon.TISNotifySelectedKeyboardInputSourceChanged"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.layoutMayHaveChanged() }
            }))
            observers.append((system, system.addObserver(forName: Self.checkNotice, object: nil, queue: .main) { [weak self] note in
                let running = note.object as? String == "running"
                MainActor.assumeIsolated { self?.checkSaid(running: running) }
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

    /// The taps were told which keys are Quit and Hide when they were made. If those keys have moved, `sync` makes
    /// the taps anew: held back on the wrong key, ⌘Q in the remote's app switcher would quit the session app here.
    private func layoutMayHaveChanged() {
        sync()
    }

    private func checkSaid(running: Bool) {
        let was = checkRunning
        checkHeard = running ? ProcessInfo.processInfo.systemUptime : nil
        if checkRunning != was { sync() }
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
        guard !shortcuts.isEmpty || commandV || windowsKeys else {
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
        guard !checkRunning else {
            remove()
            passing = "A check run from Terminal has these shortcuts until it ends."
            show("left to a check run from Terminal")
            return
        }
        // Said again below once there are taps; until then, nothing that was said of a check may linger.
        passing = nil
        guard !paused, let front = NSWorkspace.shared.frontmostApplication, SessionPointer.isSessionApp(front) else {
            remove()
            passing = nil
            show(nil)
            return
        }
        if tap != nil, client != front.processIdentifier { remove() }
        // Quit and Hide may have moved with a change of keyboard layout. macOS can hold the layout's notice back
        // while Speedy Bot is not the active app, so this is looked at here as well.
        let wantedLocal = localShortcuts?() ?? []
        if tap != nil, Self.guardedKeys() != guarded || Self.letters() != letters || wantedLocal != local { remove() }
        // What the machine in front runs, read off its screen once when it is not known yet.
        if windowsKeys || commandV { SessionOSDetector.detectFrontSession() }
        if tap == nil {
            guard !refused, !gaveUp else { show(nil); return }
            made += 1
            let number = made
            let keys = Self.guardedKeys()
            let layoutLetters = Self.letters()
            let typeHook: @Sendable () -> Void = { [weak self] in
                DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onTypeClipboard?() } }
            }
            var translation = commandV || windowsKeys
                ? KeyEventTap.Translation(locate: { client in SessionPointer.sessionUnderPointer(client: client) }, letters: layoutLetters,
                                          commandV: commandV, windowsKeys: windowsKeys, typeClipboard: typeHook)
                : nil
            translation?.local = wantedLocal
            let new = KeyEventTap(client: front.processIdentifier, shortcuts: shortcuts, guarded: keys, delivery: Self.delivery,
                                  decide: { client, keyCode in SessionPointer.shortcutBelongsToSession(client: client, keyCode: keyCode) },
                                  report: { [weak self] why in
                                      DispatchQueue.main.async { [weak self] in
                                          MainActor.assumeIsolated { self?.switchedOff(why, taps: number) }
                                      }
                                  },
                                  translation: translation)
            guard let placement = new.start() else {
                refused = true
                problem = "macOS did not let Speedy Bot watch for these shortcuts. Under System Settings > Privacy & Security > Accessibility, switch Speedy Bot off and on again."
                show("macOS refused the key taps")
                return
            }
            tap = new
            client = front.processIdentifier
            guarded = keys
            letters = layoutLetters
            local = wantedLocal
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
