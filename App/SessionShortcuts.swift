import AppKit

/// Where the pointer is when a system shortcut is pressed with a session app in front.
/// `place` is pure, so the rule is checked on every build (--selftest).
enum SessionPointer {
    /// A window from the on-screen list: only what the rule needs.
    struct Window: Sendable {
        var pid: pid_t
        var layer = 0
        var alpha = 1.0
        /// CG global coordinates, like the pointer: origin at the top left of the primary display.
        var bounds: CGRect
        /// "" without the Screen Recording permission.
        var title = ""
    }

    enum Place: String, Sendable {
        /// Over the session window that has the keyboard: the shortcut goes to the remote machine.
        case session
        /// The session app's Chat or Status window (or another small window of it) is the one in front.
        case chatWindow
        /// The session window has the keyboard, but the pointer is somewhere else.
        case elsewhere
        /// Over another app's window that lies in front of the session window.
        case otherApp
        /// The session app has no window on this desktop.
        case noWindow
    }

    /// `windows` come front to back, the way the system lists them. `client` is the session app in front.
    static func place(of point: CGPoint, client: pid_t, in windows: [Window]) -> Place {
        for w in windows {
            // Only ordinary windows count. What floats above them (the Dock, the menu bar, panels, and the
            // see-through overlays of screen-sharing and recording tools, which cover the whole screen) is left out
            // on purpose: the list cannot tell such an overlay from something that is really under the pointer.
            guard w.layer == 0, w.alpha > 0.01, w.bounds.width > 1, w.bounds.height > 1 else { continue }
            if w.pid != client {
                if w.bounds.contains(point) { return .otherApp }
                continue
            }
            // The session app's small helper windows are not what the tech is working in.
            guard w.bounds.width >= 200, w.bounds.height >= 120 else { continue }
            // Its frontmost real window is the one with the keyboard. A session window is at least 400 x 300; the
            // size also keeps Chat and Status out while their names cannot be read.
            if FocusProbe.isChatOrStatus(w.title) || w.bounds.width < 400 || w.bounds.height < 300 { return .chatWindow }
            return w.bounds.contains(point) ? .session : .elsewhere
        }
        return .noWindow
    }

    /// The windows on screen (this desktop), front to back.
    static func windowsOnScreen() -> [Window] {
        guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return raw.compactMap { d in
            guard let pid = d[kCGWindowOwnerPID as String] as? pid_t, let layer = d[kCGWindowLayer as String] as? Int,
                  let bd = d[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bd) else { return nil }
            return Window(pid: pid, layer: layer, alpha: d[kCGWindowAlpha as String] as? Double ?? 1, bounds: r,
                          title: d[kCGWindowName as String] as? String ?? "")
        }
    }

    /// What the key tap asks, on its own thread, once per hold of Command: does this shortcut belong to the session?
    /// Reads the pointer and the window list (about a millisecond) and waits for no other app.
    static func shortcutBelongsToSession(client: pid_t, keyCode: UInt16) -> Bool {
        // Straight from Quartz: WindowHitTest.pointer() can fall back on NSEvent and NSScreen, which belong to the
        // main thread.
        guard let pointer = CGEvent(source: nil)?.location else { return false }
        let found = Self.place(of: pointer, client: client, in: windowsOnScreen())
        let name = keyCode == SystemShortcut.spotlight.keyCode ? "⌘Space" : "⌘Tab"
        SpeedyShared.log.notice("session shortcuts: \(name, privacy: .public) \(found == .session ? "goes to the session" : "stays on this Mac", privacy: .public) (pointer: \(found.rawValue, privacy: .public))")
        return found == .session
    }
}

/// ⌘Space and ⌘Tab reach the remote machine. macOS acts on both itself (Spotlight, the app switcher) before the
/// session app ever sees them, so on their own they always work on this Mac. With this on, a key tap hands them to
/// the session app in front while the pointer is over its session window; anywhere else they stay with this Mac.
///
/// The tap only exists while the feature is on and Accessibility is allowed, and it is only switched on while a
/// session app is the app in front. The rest of the time no key press passes through Speedy Bot at all.
@MainActor
final class SessionShortcutsController {
    private var shortcuts: [SystemShortcut] = []
    private var paused = false
    private var tap: KeyEventTap?
    private var observer: NSObjectProtocol?
    /// The last thing written to the log, so each state is logged once and not on every check.
    private var logged = "off"

    /// The shortcuts that are switched on. None: the feature is off.
    func setShortcuts(_ wanted: [SystemShortcut]) {
        guard wanted != shortcuts else { return }
        shortcuts = wanted
        let center = NSWorkspace.shared.notificationCenter
        if wanted.isEmpty {
            if let observer { center.removeObserver(observer) }
            observer = nil
        } else if observer == nil {
            observer = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sync() }
            }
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

    /// Brings the key tap in line with the switches, the permission and the app in front. Cheap; called whenever
    /// one of them may have changed.
    func sync() {
        guard !shortcuts.isEmpty else { remove(); note("off"); return }
        guard Permissions.accessibilityTrusted else { remove(); note("waiting for the Accessibility permission"); return }
        guard !paused, let front = NSWorkspace.shared.frontmostApplication, FrontmostAppGate.isScreenConnect(front) else {
            tap?.deactivate()
            return
        }
        if tap == nil {
            let made = KeyEventTap { client, keyCode in SessionPointer.shortcutBelongsToSession(client: client, keyCode: keyCode) }
            guard let placement = made.start() else { note("macOS refused the key tap"); return }
            tap = made
            note("key tap ready (\(placement.rawValue))")
        }
        tap?.activate(pid: front.processIdentifier, shortcuts: shortcuts)
        // With a password field focused somewhere (Secure Input), macOS shows a key tap no key presses at all.
        if Permissions.secureInputActive {
            note("Secure Input is on (a password field has the keyboard): the shortcuts stay on this Mac meanwhile")
        } else if logged.hasPrefix("Secure Input is on") {
            note("Secure Input is off again")
        }
    }

    private func remove() {
        tap?.stop()
        tap = nil
    }

    private func note(_ what: String) {
        guard what != logged else { return }
        logged = what
        SpeedyShared.log.notice("session shortcuts: \(what, privacy: .public)")
    }
}
