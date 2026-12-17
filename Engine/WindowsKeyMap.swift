// Mac shortcuts as a Windows machine knows them, for a hold of ⌘ or ⌥ over a ScreenConnect session to Windows.
// Pure: no events are read or posted here, so the table is checked on every build (--selftest).
//
// ScreenConnect passes ⌘ to Windows as the Windows key and ⌥ as Alt. Over a Windows session Speedy Bot holds both
// back and sends what a Windows hand would press instead: ⌘C is Ctrl+C, ⌘Tab is Alt+Tab, ⌘Q is Alt+F4, ⌘← is
// Home, ⌥← jumps a word. Pressed and let go on its own, ⌘ or ⌥ then sends nothing (no Start menu, no menu bar).

/// A key held on the Windows machine.
public enum WindowsModifier: String, Sendable, CaseIterable, Comparable {
    case control, alt, shift, windows

    public static func < (a: Self, b: Self) -> Bool { allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)! }

    /// The Mac key ScreenConnect turns into this one (left-hand keys).
    public var macKeyCode: UInt16 {
        switch self {
        case .control: return 59   // kVK_Control
        case .alt: return 58       // kVK_Option
        case .shift: return 56     // kVK_Shift
        case .windows: return 55   // kVK_Command
        }
    }

    /// The CGEventFlags bit of that Mac key.
    public var macFlag: UInt64 {
        switch self {
        case .control: return SessionKeyRouter.control
        case .alt: return SessionKeyRouter.option
        case .shift: return SessionKeyRouter.shift
        case .windows: return SessionKeyRouter.command
        }
    }
}

public enum WindowsKeyMap {
    /// What one Mac key press becomes on the Windows machine.
    public enum Result: Sendable, Equatable {
        /// These held there, then this key (a Mac key code: ScreenConnect turns it into the Windows key) pressed.
        case press(Set<WindowsModifier>, UInt16)
        /// Type this Mac's clipboard into the session (⌘V, when that is switched on).
        case typeClipboard
    }

    /// The keys that move with the keyboard layout: the Mac key codes that mean these letters here.
    public struct Letters: Sendable, Equatable {
        public var q: UInt16, v: UInt16, z: UInt16, y: UInt16, s: UInt16
        public init(q: UInt16 = 12, v: UInt16 = 9, z: UInt16 = 6, y: UInt16 = 16, s: UInt16 = 1) {
            self.q = q; self.v = v; self.z = z; self.y = y; self.s = s
        }
    }

    // Mac key codes (Carbon kVK_*), checked against Carbon in --selftest.
    public static let tab: UInt16 = 48, space: UInt16 = 49, delete: UInt16 = 51, forwardDelete: UInt16 = 117
    public static let left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126
    public static let home: UInt16 = 115, end: UInt16 = 119, f4: UInt16 = 118, escape: UInt16 = 53, returnKey: UInt16 = 36

    /// The modifier keys' own codes (left and right): while a hold is being translated, these are held back.
    public static let modifierKeys: Set<UInt16> = [54, 55, 56, 58, 59, 60, 61, 62]

    /// The Mac key `keyCode` pressed with `flags` held (CGEventFlags bits) during a hold of ⌘ or ⌥ over a Windows
    /// session. `commandV`: ⌘V types this Mac's clipboard instead of being Ctrl+V.
    /// `switching`: ⌘Tab has the Windows app switcher open (Alt held there): Tab, Esc, the arrows and Return go to it
    /// with Alt still held, so Esc cancels and the arrows move, as in the Mac's own switcher.
    public static func translate(keyCode: UInt16, flags: UInt64, letters: Letters = Letters(), commandV: Bool, switching: Bool = false) -> Result {
        let command = flags & SessionKeyRouter.command != 0
        let option = flags & SessionKeyRouter.option != 0
        let shift = flags & SessionKeyRouter.shift != 0
        let control = flags & SessionKeyRouter.control != 0
        var base: Set<WindowsModifier> = []
        if shift { base.insert(.shift) }
        if control { base.insert(.control) }

        if switching, command, [tab, escape, left, right, up, down, returnKey].contains(keyCode) {
            return .press(keyCode == tab && shift ? [.alt, .shift] : [.alt], keyCode)
        }
        if command, !option {
            switch keyCode {
            case tab: return .press(base.subtracting([.control]).union([.alt]), tab)             // the app switcher
            case space: return .press([.windows], letters.s)                                       // Windows search
            case letters.q where !shift: return .press([.alt], f4)                                 // close the window
            case letters.v where !shift && !control && commandV: return .typeClipboard
            case letters.z where shift && !control: return .press([.control], letters.y)           // redo
            case left: return .press(base.subtracting([.control]), home)                           // start of the line
            case right: return .press(base.subtracting([.control]), end)                           // end of the line
            case up: return .press(base.union([.control]), home)                                   // top of the document
            case down: return .press(base.union([.control]), end)                                  // end of the document
            default: return .press(base.union([.control]), keyCode)                                // ⌘ is Ctrl
            }
        }
        if option, !command {
            switch keyCode {
            case left, right, delete, forwardDelete: return .press(base.union([.control]), keyCode)  // a word at a time
            default: return .press(base.union([.alt]), keyCode)                                       // ⌥ is Alt
            }
        }
        // Both: ⌘ is Ctrl and ⌥ is Alt.
        return .press(base.union([.control, .alt]), keyCode)
    }

    /// A press's description for the log and the self-test: "Ctrl+Shift+key 6".
    public static func describe(_ result: Result, names: [UInt16: String] = [:]) -> String {
        switch result {
        case .typeClipboard: return "type the clipboard"
        case .press(let held, let key):
            let mods = held.sorted().map { ["control": "Ctrl", "alt": "Alt", "shift": "Shift", "windows": "Win"][$0.rawValue]! }
            let keyName = names[key] ?? [tab: "Tab", space: "Space", delete: "Backspace", forwardDelete: "Delete", left: "Left",
                                         right: "Right", down: "Down", up: "Up", home: "Home", end: "End", f4: "F4", escape: "Esc",
                                         returnKey: "Return"][key] ?? "key \(key)"
            return (mods + [keyName]).joined(separator: "+")
        }
    }
}
