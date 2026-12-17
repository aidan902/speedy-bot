// Which key events of a system shortcut (⌘Space, ⌘Tab) belong to the remote session instead of this Mac.
// Pure: no events are read or posted here, so the rules can be checked on every build (--selftest).

/// A shortcut macOS acts on itself before the app in front ever sees it.
public struct SystemShortcut: Sendable, Equatable {
    public let keyCode: UInt16
    /// Modifiers that must be held (CGEventFlags bits), and ones that may be held as well.
    public let required: UInt64
    public let optional: UInt64

    public init(keyCode: UInt16, required: UInt64, optional: UInt64 = 0) {
        self.keyCode = keyCode; self.required = required; self.optional = optional
    }

    /// ⌘Space: Spotlight.
    public static let spotlight = SystemShortcut(keyCode: 49, required: SessionKeyRouter.command)
    /// ⌘Tab, and ⇧⌘Tab to go backwards: the app switcher.
    public static let appSwitcher = SystemShortcut(keyCode: 48, required: SessionKeyRouter.command, optional: SessionKeyRouter.shift)

    func matches(keyCode: UInt16, modifiers: UInt64) -> Bool {
        keyCode == self.keyCode && modifiers & required == required && modifiers & ~(required | optional) == 0
    }
}

/// Decides, key event by key event, whether it goes to the session (`.redirect`) or stays on this Mac (`.pass`).
///
/// The choice is made once per hold of the Command key, at the first shortcut key that goes down, and kept
/// until Command is let go: ⌘Tab-Tab-Tab is one trip through one machine's app switcher, wherever the pointer
/// drifts meanwhile. A key whose press went to the session has its release sent there too.
public struct SessionKeyRouter: Sendable {
    public enum Kind: Sendable { case keyDown, keyUp, flagsChanged }
    public enum Verdict: Sendable, Equatable { case pass, redirect }

    // The modifier bits of CGEventFlags (checked against CoreGraphics in --selftest).
    public static let shift: UInt64 = 0x0002_0000
    public static let control: UInt64 = 0x0004_0000
    public static let option: UInt64 = 0x0008_0000
    public static let command: UInt64 = 0x0010_0000
    /// Caps Lock, fn and the number-pad bit say nothing about which shortcut was pressed.
    public static let modifierMask: UInt64 = shift | control | option | command

    /// The shortcuts that are switched on.
    public var shortcuts: [SystemShortcut]
    /// This hold of Command: true = the session has it, false = this Mac has it, nil = not decided yet.
    private var remote: Bool?
    /// Keys whose key-down went to the session and that are still down.
    private var redirected: Set<UInt16> = []

    public init(shortcuts: [SystemShortcut] = []) { self.shortcuts = shortcuts }

    /// `decide` is asked at most once per hold of Command: is this shortcut for the session right now?
    public mutating func handle(_ kind: Kind, keyCode: UInt16, flags: UInt64, decide: () -> Bool) -> Verdict {
        let modifiers = flags & Self.modifierMask
        switch kind {
        case .flagsChanged:
            // Modifier keys always reach this Mac (and the session app in front) the ordinary way.
            if modifiers & Self.command == 0 { remote = nil }
            return .pass
        case .keyDown:
            // A key without Command means Command is up, even if its release was never seen.
            guard modifiers & Self.command != 0 else { remote = nil; return .pass }
            guard shortcuts.contains(where: { $0.matches(keyCode: keyCode, modifiers: modifiers) }) else { return .pass }
            if remote == nil { remote = decide() }
            guard remote == true else { return .pass }
            redirected.insert(keyCode)
            return .redirect
        case .keyUp:
            // Whatever is held by now: the release follows its press.
            return redirected.remove(keyCode) == nil ? .pass : .redirect
        }
    }

    /// Forgets the hold in progress. Returns the keys whose press went to the session and whose release has not.
    public mutating func reset() -> [UInt16] {
        let down = redirected.sorted()
        redirected = []
        remote = nil
        return down
    }
}
