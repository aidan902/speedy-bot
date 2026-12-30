import AppKit
import ApplicationServices

/// ⇧ while picking a login in the 1Password panel: the password waits for the tech's next click on the session's
/// remote screen, then goes where that click put the keyboard. Speedy Bot cannot see which box on the remote PC is
/// active, but it can see the click.
///
/// Only a plain left click on the remote screen of the same session window counts: not its title bar or toolbar
/// (those are ScreenConnect's own controls), not another window, not the remote browser's address bar. A key, any other
/// click, another app coming forward, Esc, or `seconds` passing without a click calls it off, and nothing is typed.
@MainActor
enum SessionClick {
    enum Outcome: Equatable {
        case clicked
        /// Why nothing will be typed, for the note.
        case cancelled(String)
    }

    /// How long after the click is let go before typing starts, so the remote has moved its keyboard to the box.
    /// A second click meanwhile (a double-click) starts the wait again.
    static let settle: TimeInterval = 0.35

    /// `addressBar`: bands down the window (0 = top, 1 = bottom) where the remote browser's address bar was read.
    static func next(windowID: CGWindowID, pid: pid_t, seconds: TimeInterval, addressBar: [ClosedRange<Double>],
                     stopped: @escaping @MainActor () -> Bool) async -> Outcome {
        let wait = Wait(windowID: windowID, pid: pid, addressBar: addressBar)
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown, .keyDown]) { event in
            let type = event.type
            let point = WindowHitTest.pointer()
            MainActor.assumeIsolated { wait.handle(type, at: point) }
        }
        // A click in one of Speedy Bot's own windows never reaches the global monitor.
        let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { event in
            MainActor.assumeIsolated { wait.finish(.cancelled("You clicked in Speedy Bot")) }
            return event
        }
        defer {
            if let global { NSEvent.removeMonitor(global) }
            if let local { NSEvent.removeMonitor(local) }
        }
        let deadline = Date().addingTimeInterval(seconds)
        while wait.outcome == nil {
            if stopped() { return .cancelled("Stopped") }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { return .cancelled("You moved to another app") }
            if let up = wait.releasedAt, Date().timeIntervalSince(up) >= settle { return .clicked }
            // Before any click: up to `seconds`. A click held down (not let go) gets a few seconds more, then it is off.
            if wait.downAt == nil, Date() > deadline { return .cancelled("No click in the session within \(Int(seconds)) seconds") }
            if let down = wait.downAt, wait.releasedAt == nil, Date().timeIntervalSince(down) > 3 { return .cancelled("The click was held down too long") }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return wait.outcome ?? .cancelled("Stopped")
    }

    /// Why a click at `point` (screen coordinates, top-left origin) does not count, or nil when it is on the session's
    /// remote screen. `role`: what accessibility finds there (ScreenConnect's remote screen is the bare window).
    /// `under`: the window in front at that point and its frame (nil: none).
    static func refusal(point: CGPoint, under: (id: CGWindowID, bounds: CGRect)?, windowID: CGWindowID, role: String?,
                        addressBar: [ClosedRange<Double>]) -> String? {
        guard let under, under.id == windowID else { return "You clicked outside the session window" }
        guard role == (kAXWindowRole as String) else { return "That click was on ScreenConnect's toolbar or title bar, not the remote screen" }
        let down = (point.y - under.bounds.minY) / max(under.bounds.height, 1)
        if addressBar.contains(where: { $0.contains(down) }) { return "That click was on the remote browser's address bar" }
        return nil
    }

    @MainActor
    private final class Wait {
        let windowID: CGWindowID
        let app: AXUIElement
        let addressBar: [ClosedRange<Double>]
        var outcome: Outcome?
        var downAt: Date?
        var releasedAt: Date?

        init(windowID: CGWindowID, pid: pid_t, addressBar: [ClosedRange<Double>]) {
            self.windowID = windowID
            self.app = AXUIElementCreateApplication(pid)
            self.addressBar = addressBar
        }

        func finish(_ outcome: Outcome) { if self.outcome == nil { self.outcome = outcome } }

        func handle(_ type: NSEvent.EventType, at point: CGPoint) {
            guard outcome == nil else { return }
            switch type {
            case .keyDown: finish(.cancelled("A key was pressed"))
            case .rightMouseDown, .otherMouseDown: finish(.cancelled("That was not a left click"))
            case .leftMouseDown:
                let under = WindowHitTest.windowUnder(point).map { (id: $0.windowID, bounds: $0.bounds) }
                if let why = SessionClick.refusal(point: point, under: under, windowID: windowID,
                                                  role: role(at: point), addressBar: addressBar) {
                    finish(.cancelled(why))
                } else {
                    downAt = Date()
                    releasedAt = nil   // a double-click: wait for its second release
                }
            case .leftMouseUp:
                if downAt != nil { releasedAt = Date() }
            default: break
            }
        }

        private func role(at point: CGPoint) -> String? {
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let hit else { return nil }
            var value: AnyObject?
            guard AXUIElementCopyAttributeValue(hit, kAXRoleAttribute as CFString, &value) == .success else { return nil }
            return value as? String
        }
    }
}
