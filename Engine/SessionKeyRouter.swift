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

/// Decides, key event by key event, whether it stays on this Mac (`.pass`), goes to the session (`.redirect`)
/// or goes nowhere (`.swallow`).
///
/// The choice is made once per hold of the Command key, at the first shortcut key that goes down, and kept
/// until Command is let go: ⌘Tab-Tab-Tab is one trip through one machine's app switcher, wherever the pointer
/// drifts meanwhile. A key whose press went to the session has its release sent there too. A hold in which a
/// screenshot was started first (⇧⌘4) is this Mac's without asking, and so is one in which a shortcut key is
/// let go that nobody saw go down.
public struct SessionKeyRouter: Sendable {
    public enum Kind: Sendable { case keyDown, keyUp, flagsChanged }
    public enum Verdict: Sendable, Equatable { case pass, redirect, swallow }

    // The modifier bits of CGEventFlags (checked against CoreGraphics in --selftest).
    public static let shift: UInt64 = 0x0002_0000
    public static let control: UInt64 = 0x0004_0000
    public static let option: UInt64 = 0x0008_0000
    public static let command: UInt64 = 0x0010_0000
    /// Caps Lock, fn and the number-pad bit say nothing about which shortcut was pressed.
    public static let modifierMask: UInt64 = shift | control | option | command
    /// The keys of macOS's own screenshot shortcuts: 3, 4, 5 and 6 on the top row, pressed with ⇧⌘ (checked
    /// against the key codes in --selftest). What is pressed next in the same hold belongs to the screenshot
    /// (⇧⌘4, then Space, picks a window), so that hold is this Mac's.
    public static let screenshotKeys: Set<UInt16> = [20, 21, 23, 22]

    /// The shortcuts that are switched on.
    public var shortcuts: [SystemShortcut]
    /// Keys that, with Command, act on the session app itself and never reach the remote: its own Quit and Hide.
    /// Once a hold belongs to the session they are swallowed. In the remote machine's app switcher, Q and H mean
    /// "quit / hide the app I picked"; left alone they would quit or hide the session app on this Mac instead.
    /// Whatever else is held with Command makes no difference: with Shift still down from stepping backwards,
    /// Q would be this Mac's Log Out.
    public var guarded: Set<UInt16>
    /// Command is down, as far as the events seen so far say.
    public private(set) var commandIsDown = false
    /// This hold of Command: true = the session has it, false = this Mac has it, nil = not decided yet.
    private var remote: Bool?
    /// Keys whose key-down went to the session and that are still down.
    private var redirected: Set<UInt16> = []
    /// Keys whose key-down was swallowed and that are still down.
    private var swallowed: Set<UInt16> = []
    /// The shortcuts' keys whose press has come by in this hold of Command, whatever was held with them.
    private var pressed: Set<UInt16> = []

    public init(shortcuts: [SystemShortcut] = [], guarded: Set<UInt16> = []) {
        self.shortcuts = shortcuts
        self.guarded = guarded
    }

    /// Is this key, with these modifiers held, one of the shortcuts that are switched on?
    public func isShortcut(keyCode: UInt16, flags: UInt64) -> Bool {
        shortcuts.contains { $0.matches(keyCode: keyCode, modifiers: flags & Self.modifierMask) }
    }

    /// Is this the key of one of them, whatever is held with it?
    private func isShortcutKey(_ keyCode: UInt16) -> Bool { shortcuts.contains { $0.keyCode == keyCode } }

    /// Would `handle` have to ask where this shortcut belongs? Lets the caller find the answer first, at its own
    /// pace, and then pass it in.
    public func needsDecision(_ kind: Kind, keyCode: UInt16, flags: UInt64, isRepeat: Bool = false) -> Bool {
        kind == .keyDown && !isRepeat && remote == nil && isShortcut(keyCode: keyCode, flags: flags)
    }

    /// `decide` is asked at most once per hold of Command: is this shortcut for the session right now?
    ///
    /// `isRepeat`: the key is being held and repeats. `late`: the event, or the answer to `decide`, took so long
    /// that macOS may have gone ahead and acted on the key itself; sent to the session as well, it would act on
    /// both machines.
    public mutating func handle(_ kind: Kind, keyCode: UInt16, flags: UInt64, isRepeat: Bool = false, late: Bool = false,
                                decide: () -> Bool) -> Verdict {
        let modifiers = flags & Self.modifierMask
        switch kind {
        case .flagsChanged:
            // Modifier keys always reach this Mac (and the session app in front) the ordinary way. Command going
            // down starts a hold with nothing decided; Command coming up ends it.
            let down = modifiers & Self.command != 0
            if down != commandIsDown { commandIsDown = down; remote = nil; pressed = [] }
            return .pass
        case .keyDown:
            if isShortcutKey(keyCode) { pressed.insert(keyCode) }
            // A held key repeats. It counts once: the remote machine would take every repeat for a new press.
            if isRepeat, redirected.contains(keyCode) || swallowed.contains(keyCode) { return .swallow }
            if isShortcut(keyCode: keyCode, flags: flags) {
                if late {
                    // Too late to be sure this Mac has not acted on it. In a hold the session already has, the
                    // press goes nowhere: passed on, it would open this Mac's switcher over the remote one for
                    // certain. Any other hold is this Mac's from here on.
                    if remote == true {
                        // Kept, so that its release goes nowhere either. Not a repeat: that press was let through.
                        if !isRepeat, !redirected.contains(keyCode) { swallowed.insert(keyCode) }
                        return .swallow
                    }
                    remote = false
                    return .pass
                }
                if isRepeat {
                    // Down since before Command was (Space held, then Command): not a press of the shortcut.
                    if remote == true { return .swallow }
                    remote = false
                    return .pass
                }
                if remote == nil { remote = decide() }
                guard remote == true else { return .pass }
                redirected.insert(keyCode)
                return .redirect
            }
            if remote == true, modifiers & Self.command != 0, guarded.contains(keyCode) {
                // A repeat of a press that was let through before the session had the hold is dropped as well,
                // but not kept: the release of that press has to follow it.
                if !isRepeat { swallowed.insert(keyCode) }
                return .swallow
            }
            // A screenshot has just been started on this Mac. The keys that follow in this hold are part of it,
            // and the tool's crosshair is not on screen yet to say so.
            if remote == nil, modifiers & (Self.command | Self.shift) == Self.command | Self.shift, Self.screenshotKeys.contains(keyCode) {
                remote = false
            }
            return .pass
        case .keyUp:
            // Whatever is held by now: the release follows its press.
            if redirected.remove(keyCode) != nil { return .redirect }
            if swallowed.remove(keyCode) != nil { return .swallow }
            // A shortcut key is let go, and in this hold nobody saw it go down: its press got by before the keys
            // were being watched (it came in the same instant as Command), and this Mac has acted on it. The
            // rest of the hold is this Mac's as well, or one hold would work on both machines.
            if holdIsOpen, isShortcutKey(keyCode), !pressed.contains(keyCode) { remote = false }
            return .pass
        }
    }

    /// Key presses have to be watched: a hold of Command that may still go to the session, or a key that was
    /// taken and is still down. A hold that belongs to this Mac needs no watching.
    public var wantsKeys: Bool { (commandIsDown && remote != false) || !redirected.isEmpty || !swallowed.isEmpty }

    /// The hold in progress stays with this Mac, whatever is pressed (it began before anyone was watching).
    public mutating func keepLocal() { remote = false }

    /// Command is held, and whose hold it is has not been decided yet.
    public var holdIsOpen: Bool { commandIsDown && remote == nil }

    /// The keys whose press went to the session and whose release has not.
    public var down: [UInt16] { redirected.sorted() }

    /// This key's press was taken (sent to the session, or dropped) and it has not been let go yet.
    public func holds(_ keyCode: UInt16) -> Bool { redirected.contains(keyCode) || swallowed.contains(keyCode) }

    /// This key being down is accounted for: its press came by in this hold of Command, or it was taken and has
    /// not been let go yet.
    public func knows(_ keyCode: UInt16) -> Bool { pressed.contains(keyCode) || holds(keyCode) }

    /// Forgets taken keys that are no longer down (their release never came by). Returns those whose press went
    /// to the session: the session still has to be told that they were let go.
    public mutating func dropReleased(isDown: (UInt16) -> Bool) -> [UInt16] {
        swallowed = swallowed.filter(isDown)
        let gone = redirected.filter { !isDown($0) }.sorted()
        redirected.subtract(gone)
        return gone
    }

    /// Forgets the hold in progress. Returns the keys whose press went to the session and whose release has not.
    public mutating func reset() -> [UInt16] {
        let down = redirected.sorted()
        redirected = []
        swallowed = []
        pressed = []
        commandIsDown = false
        remote = nil
        return down
    }
}

/// How long ago a key event happened, read off its stamp.
///
/// The stamps do not all count in the same unit. A key from the keyboard itself is reported to reach the taps
/// stamped in the system's clock ticks (on Apple silicon a tick is 41⅔ ns), while a key that a program enters
/// is stamped in nanoseconds (measured on GitHub's Apple-silicon Macs). Read in the wrong unit, every key from
/// the keyboard would look minutes or days old. Both units count from the same moment, so of the two readings
/// the one nearer to now is the one meant. On Intel a tick is a nanosecond and the two readings agree.
public enum EventAge {
    public enum Unit: String, Sendable { case nanoseconds, ticks }

    /// `nowNanos` and `nowTicks`: now, on the clock the stamps count on, in each unit. A tick is
    /// `tickNumer / tickDenom` nanoseconds. nil: the stamp says nothing usable.
    public static func of(stamp: UInt64, nowNanos: UInt64, nowTicks: UInt64, tickNumer: UInt32, tickDenom: UInt32) -> (nanoseconds: UInt64, unit: Unit)? {
        guard stamp > 0, tickNumer > 0, tickDenom > 0 else { return nil }
        // In floating point: the readings that are wrong can be far off, and only the size of the right one matters.
        let asNanos = Double(nowNanos) - Double(stamp)
        let asTicks = (Double(nowTicks) - Double(stamp)) * Double(tickNumer) / Double(tickDenom)
        let ticksDiffer = tickNumer != tickDenom
        let (age, unit) = ticksDiffer && abs(asTicks) < abs(asNanos) ? (asTicks, Unit.ticks) : (asNanos, Unit.nanoseconds)
        // A stamp a moment ahead of now: the clocks were read a little apart. One far ahead means nothing.
        if age < 0 { return age > -1e9 ? (0, unit) : nil }
        return (UInt64(min(age, 1e18)), unit)
    }
}
