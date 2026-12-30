import AppKit
import Carbon.HIToolbox

/// What the Password key's search learned from the session window: the sites a browser shows there, and a note
/// about a Windows sign-in, admin or lock screen when one is showing instead.
struct PageReading: Sendable {
    var hosts: [String]
    var windowsNote: String?
}

/// A Windows sign-in screen, admin prompt (User Account Control) or lock screen, read off the session window.
/// Only used when no web address is on the screen. Read from the boxes' grey placeholder words ("User name",
/// "Password", "PIN") and the words Windows puts around them.
enum WindowsPrompt: Equatable, Sendable {
    /// The sign-in screen. `userBox`: a User name box is showing (Other user), with the keyboard in it.
    case signIn(userBox: Bool)
    /// User Account Control asking for an administrator's user name and password.
    case adminPrompt(userBox: Bool)
    /// The picture with the clock: the sign-in boxes are not showing yet.
    case lockScreen
    /// "Press Ctrl+Alt+Delete to unlock": a key press cannot get past it.
    case ctrlAltDel
    /// Windows wants a PIN, not a password.
    case pin
    /// "Enter your credentials" (Windows Security: a network share, Run as different user), the keyboard in User name.
    case credentials

    /// Letters and digits only, lower-case: OCR spacing and punctuation vary.
    private static func squash(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }

    private static let weekdays = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]

    /// The Windows desktop is up, so the PC is already logged in: its taskbar (the clock's time or date in the bottom
    /// corner, the search box) or the Recycle Bin shows. The sign-in and lock screens never show those.
    static func desktopShowing(_ lines: [SessionProbe.Line]) -> Bool {
        lines.contains { line in
            let words = squash(line.text)
            if words == "recyclebin" || words == "typeheretosearch" { return true }
            guard line.top > 0.9 else { return false }
            let text = line.text.trimmingCharacters(in: .whitespaces)
            // Nothing on the sign-in or lock screen is this low down: their big clock is well above it.
            return words == "search"
                || text.range(of: #"^\d{1,2}:\d{2}$"#, options: .regularExpression) != nil
                || text.range(of: #"^\d{4}[/.-]\d{1,2}[/.-]\d{1,2}$"#, options: .regularExpression) != nil
                || text.range(of: #"^\d{1,2}:\d{2}\s*[AaPp]\.?[Mm]\.?(\s+\d{1,2}[/.-]\d{1,2}[/.-]\d{2,4})?$"#, options: .regularExpression) != nil
                || text.range(of: #"^\d{1,2}[/.-]\d{1,2}[/.-]\d{2,4}$"#, options: .regularExpression) != nil
        }
    }

    static func read(_ lines: [SessionProbe.Line]) -> WindowsPrompt? {
        let squashed = lines.map { squash($0.text) }
        func box(_ word: String) -> Bool { squashed.contains(word) }
        func says(_ words: String) -> Bool { squashed.contains { $0.contains(words) } }
        let userBox = box("username")
        let passwordBox = box("password")
        if (says("useraccountcontrol") || says("doyouwanttoallowthisapp") || says("enteranadminusername")), passwordBox {
            return .adminPrompt(userBox: userBox)
        }
        if says("windowssecurity") || says("enternetworkcredentials") || says("enteryourcredentials"), userBox, passwordBox { return .credentials }
        // On a PC that is already logged in, "Password" with "Sign in to…" or "Reset password" is a web page or a
        // program's own window, and so is Microsoft's "Sign in to your account" anywhere: it gets the password alone.
        // Enter there would submit it before the tech is ready. Windows' own words still count, and so does another
        // PC's screen inside a Remote Desktop or Hyper-V window.
        let windowsOwn = box("otheruser") || says("howdoisignintoanotherdomain") || says("iforgotmypin") || says("pressctrlaltdel")
            || says("remotedesktopconnection") || says("virtualmachineconnection")
        if desktopShowing(lines) || says("signintoyouraccount"), !windowsOwn { return nil }
        if says("ctrlaltdelete") || says("ctrlaltdel") { return .ctrlAltDel }
        let signInWords = says("signinoptions") || box("otheruser") || says("signinto") || says("iforgotmypassword")
            || says("iforgotmypin") || says("howdoisignintoanotherdomain") || says("resetpassword")
        if box("pin"), !passwordBox, signInWords { return .pin }
        if passwordBox, signInWords { return .signIn(userBox: userBox) }
        let clock = lines.contains { $0.text.trimmingCharacters(in: .whitespaces).range(of: #"^\d{1,2}:\d{2}$"#, options: .regularExpression) != nil }
        let date = squashed.contains { line in weekdays.contains { line.hasPrefix($0) } }
        if clock, date, !passwordBox, !userBox { return .lockScreen }
        return nil
    }

    /// The Windows prompt showing in a session, or nil. With a web address on the screen only an admin prompt or a
    /// credentials box counts: those open over a browser, and its page must not hide them (the password alone would
    /// land in their User name box, in plain text). A sign-in or lock screen never shows an address.
    static func showing(in lines: [SessionProbe.Line]) -> WindowsPrompt? {
        guard let prompt = read(lines) else { return nil }
        switch prompt {
        case .adminPrompt, .credentials: return prompt
        case .signIn, .lockScreen, .ctrlAltDel, .pin: return OnePassword.pageHosts(in: lines).isEmpty ? prompt : nil
        }
    }

    /// Right after the lock screen was woken: a bare Password box (a PC with one local account shows no other words)
    /// is its sign-in.
    static func afterWake(_ lines: [SessionProbe.Line]) -> WindowsPrompt {
        if let prompt = read(lines) { return prompt }
        let squashed = lines.map { squash($0.text) }
        return squashed.contains("password") ? .signIn(userBox: squashed.contains("username")) : .lockScreen
    }

    /// Shown in the search box, so the tech knows what one press will do.
    var note: String {
        switch self {
        case .signIn(true): return "Windows sign-in: types .\\user (this PC's own account), Tab, the password, then Enter"
        case .signIn(false): return "Windows sign-in: types the password, then Enter"
        case .adminPrompt(true): return "Windows admin prompt: types .\\user, Tab, the password, then Enter"
        case .adminPrompt(false): return "Windows admin prompt: types the password, then Enter"
        case .lockScreen: return "Windows lock screen: woken first, then signed in"
        case .ctrlAltDel: return "Windows wants Ctrl+Alt+Delete first (ScreenConnect's button)"
        case .pin: return "Windows is asking for a PIN, not a password"
        case .credentials: return "Windows Security: types the username, Tab, then the password"
        }
    }

    enum Typing: Equatable { case text(String), refuse(String) }

    /// What one press types here, or why nothing is typed.
    func typing(username: String, password: String) -> Typing {
        switch self {
        case .signIn(true), .adminPrompt(true):
            // With the keyboard in the User name box, a password typed alone would show there in plain text.
            guard !username.isEmpty else { return .refuse("Windows wants a user name and that login has none. Nothing was typed") }
            return .text(Self.localAccount(username) + "\t" + password + "\n")
        case .signIn(false), .adminPrompt(false):
            return .text(password + "\n")
        case .lockScreen:
            return .refuse("Could not get past the Windows lock screen. Click it once in the session, then press Password again")
        case .ctrlAltDel:
            return .refuse("Windows wants Ctrl+Alt+Delete first. Use ScreenConnect's Ctrl+Alt+Del, then press Password again")
        case .pin:
            return .refuse("Windows is asking for a PIN. Choose Sign-in options and the password, then press Password again")
        case .credentials:
            guard !username.isEmpty else { return .refuse("Windows wants a user name and that login has none. Nothing was typed") }
            return .text(username + "\t" + password)   // as saved: the account is another machine's
        }
    }

    /// A plain user name ("LocalAdmin") as this PC's own account (".\LocalAdmin"), not the domain's. A name that
    /// already says where it belongs ("CORP\jsmith", "jsmith@example.edu") is typed as saved.
    static func localAccount(_ name: String) -> String {
        name.contains("\\") || name.contains("@") ? name : ".\\" + name
    }

    /// A bare Shift tap: it lifts the lock screen picture and types nothing anywhere.
    static func wake() {
        let source = TextTyper.makeSource()
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Shift), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Shift), keyDown: false) else { return }
        down.flags = .maskShift
        up.flags = []
        down.post(tap: .cgSessionEventTap)
        usleep(40_000)
        up.post(tap: .cgSessionEventTap)
    }
}

/// How a pick is typed. `auto` (a click on the row, 1–5, or the Password key again): on a Windows sign-in or admin
/// prompt whatever the screen asks for, then Enter; elsewhere the password. The others are the box's buttons: Return
/// does the first of them in the row (`PanelSlot.returnKind`), ⌥Return is userAndPassword.
enum PickKind: String, Sendable, CaseIterable {
    case auto, userAndPassword, passwordOnly, userOnly

    /// The panel's buttons, in words.
    var title: String {
        switch self {
        case .auto: return "Type"
        case .userAndPassword: return "Username + Password"
        case .passwordOnly: return "Password"
        case .userOnly: return "Username"
        }
    }

    var help: String {
        switch self {
        case .auto: return "Type it the suggested way"
        case .userAndPassword: return "Type the username, Tab, then the password"
        case .passwordOnly: return "Type the password"
        case .userOnly: return "Type the username"
        }
    }

    /// What one pick types. `prompt`: the Windows screen showing in the session (nil anywhere else).
    func text(username: String, password: String, prompt: WindowsPrompt?) -> WindowsPrompt.Typing {
        // A lock screen still up, Ctrl+Alt+Delete or a PIN: nothing can be typed, whichever button.
        if let prompt, [.lockScreen, .ctrlAltDel, .pin].contains(prompt) { return prompt.typing(username: username, password: password) }
        let windows = prompt != nil && prompt != .credentials
        let userBox = prompt == .signIn(userBox: true) || prompt == .adminPrompt(userBox: true) || prompt == .credentials
        let enter = windows ? "\n" : ""
        func user() -> String { windows ? WindowsPrompt.localAccount(username) : username }
        switch self {
        case .auto:
            return prompt?.typing(username: username, password: password) ?? .text(password)
        case .userAndPassword:
            guard !username.isEmpty else { return .refuse("That login has no username. Use Password") }
            return .text(user() + "\t" + password + enter)
        case .passwordOnly:
            // The keyboard is in Windows' User name box: the password would show there in plain text.
            if userBox { return .refuse("Windows is showing a User name box, where a password would show in plain text. Use Username + Password") }
            return .text(password + enter)
        case .userOnly:
            guard !username.isEmpty else { return .refuse("That login has no username") }
            return .text(user())
        }
    }
}

/// Whether Enter is pressed after a 1Password pick has typed its password (Settings, 1Password passwords). A Windows
/// sign-in or admin prompt in the session always gets its Enter, whatever this says, so it signs straight in.
enum PasswordEnter: String, CaseIterable, Identifiable, Sendable {
    /// No Enter (as before this choice existed).
    case never
    /// Enter only when the login was picked with Return (or Enter) in the panel; a click, 1–5 or the Password key
    /// pressed again types it without.
    case afterReturn
    case always

    var id: String { rawValue }
    var title: String {
        switch self {
        case .never: return "Don't press Enter"
        case .afterReturn: return "Press Enter when I pick with Return"
        case .always: return "Always press Enter"
        }
    }

    static let key = "passwordEnter"
    static var current: PasswordEnter {
        get { SpeedyShared.defaults.string(forKey: key).flatMap(PasswordEnter.init(rawValue:)) ?? .never }
        set { SpeedyShared.defaults.set(newValue.rawValue, forKey: key) }
    }

    /// How long after the last key of the password Enter is pressed, so the remote has all of it first.
    static let delay: Duration = .milliseconds(100)

    /// What a pick types, and why Enter follows it (nil: no Enter). `text`: what `PickKind.text` gave for `prompt`;
    /// `byReturn`: the pick was made with Return in the panel. A Windows sign-in's own Enter is taken off the end of the
    /// text and pressed after it like any other, so every Enter waits for the whole password. Username alone never gets one.
    static func split(_ text: String, prompt: WindowsPrompt?, kind: PickKind, byReturn: Bool,
                      setting: PasswordEnter) -> (text: String, enter: String?) {
        if prompt != nil, text.hasSuffix("\n") { return (String(text.dropLast()), "Windows sign-in") }
        guard kind != .userOnly else { return (text, nil) }
        switch setting {
        case .never: return (text, nil)
        case .afterReturn: return (text, byReturn ? "picked with Return" : nil)
        case .always: return (text, "always")
        }
    }
}

/// What a row of the 1Password panel shows, left to right: three buttons and the login's own details ("info").
/// The tech can move them about (right-click a button, or Settings).
enum PanelSlot: String, CaseIterable, Sendable {
    case password, info, username, both

    var kind: PickKind? {
        switch self {
        case .password: return .passwordOnly
        case .username: return .userOnly
        case .both: return .userAndPassword
        case .info: return nil
        }
    }

    var title: String { kind?.title ?? "Login info" }

    /// What Return does in the panel: the row's first button (Password, unless the tech moved another before it;
    /// the login's details are not a button and are passed over).
    static func returnKind(in order: [PanelSlot]) -> PickKind {
        complete(order).lazy.compactMap(\.kind).first ?? .passwordOnly
    }

    private static let orderKey = "passwordPanelLayout"
    static let defaultOrder: [PanelSlot] = [.password, .info, .username, .both]

    static var order: [PanelSlot] {
        get { complete((SpeedyShared.defaults.stringArray(forKey: orderKey) ?? []).compactMap(PanelSlot.init(rawValue:))) }
        set { SpeedyShared.defaults.set(complete(newValue).map(\.rawValue), forKey: orderKey) }
    }

    /// Each slot exactly once: the order given, then any missing in the default order.
    static func complete(_ order: [PanelSlot]) -> [PanelSlot] {
        var seen = Set<PanelSlot>()
        let kept = order.filter { seen.insert($0).inserted }
        return kept + defaultOrder.filter { !kept.contains($0) }
    }

    /// `order` with `slot` moved one place left (negative `by`) or right.
    static func moved(_ slot: PanelSlot, by step: Int, in order: [PanelSlot]) -> [PanelSlot] {
        var list = complete(order)
        guard let i = list.firstIndex(of: slot) else { return list }
        list.swapAt(i, min(max(i + step, 0), list.count - 1))
        return list
    }
}

/// Which 1Password login the tech picked on which machine (the ScreenConnect session's name), kept on this Mac so
/// it comes first next time there, and is suggested on machines whose names start the same (LAB-ROOM12,
/// LAB-LOBBY). Only the item's id is kept, never a password.
enum PickMemory {
    private static let key = "passwordPicksByMachine"
    private static let keep = 500

    struct Pick: Sendable { let id: String; let at: Double }

    /// "ScreenConnect - LAB-ROOM12 - Connected" -> "LAB-ROOM12".
    static func machine(fromTitle title: String) -> String? {
        var parts = title.components(separatedBy: " - ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let first = parts.first?.lowercased(), first == "screenconnect" || first == "connectwise control" { parts.removeFirst() }
        // The session's state ends the title: Connected, Disconnected, "Waiting for your guest…" and the like.
        if parts.count > 1, let last = parts.last?.lowercased(),
           ["connected", "connecting", "reconnecting", "disconnected", "stopped"].contains(last) || last.hasPrefix("waiting") { parts.removeLast() }
        let name = parts.joined(separator: " - ").uppercased()
        return name.isEmpty ? nil : name
    }

    /// Names that start this way say nothing about whose machine it is.
    private static let generic: Set<String> = ["DESKTOP", "LAPTOP", "WIN", "WINDOWS", "PC", "USER", "WORKSTATION", "SURFACE",
                                               "DELL", "HP", "LENOVO", "ACER", "ASUS", "MAC", "MACBOOK", "IMAC", "ADMIN", "OWNER", "NEW"]

    /// "LAB-ROOM12" -> "LAB"; nil for a name with no separator, or a generic start (DESKTOP-4F2K9).
    static func prefix(of machine: String) -> String? {
        guard let cut = machine.firstIndex(where: { $0 == "-" || $0 == "_" || $0 == " " }) else { return nil }
        let start = String(machine[..<cut]).uppercased()
        guard start.count >= 2, !start.allSatisfy(\.isNumber), !generic.contains(start) else { return nil }
        return start
    }

    /// The login to choose first on `machine`, and the note saying why.
    static func choose(from picks: [String: Pick], machine: String) -> (id: String, note: String)? {
        if let exact = picks[machine] { return (exact.id, "Used last time on \(machine)") }
        guard let start = prefix(of: machine) else { return nil }
        let same = picks.filter { $0.key != machine && prefix(of: $0.key) == start }.max { $0.value.at < $1.value.at }
        return same.map { ($0.value.id, "Used on \($0.key) (same name start)") }
    }

    static func recall(machine: String) -> (id: String, note: String)? { choose(from: load(), machine: machine) }

    private static let recentKey = "passwordPicksRecent"

    /// The logins picked lately, anywhere, newest first (item ids only, never a password). They fill the search's
    /// five rows when the page and the machine say nothing.
    static func recent() -> [String] { SpeedyShared.defaults.stringArray(forKey: recentKey) ?? [] }

    static func rememberUse(itemID: String) {
        let list = [itemID] + recent().filter { $0 != itemID }
        SpeedyShared.defaults.set(Array(list.prefix(20)), forKey: recentKey)
    }

    static func remember(itemID: String, machine: String) {
        var picks = load()
        picks[machine] = Pick(id: itemID, at: Date().timeIntervalSince1970)
        if picks.count > keep {
            for old in picks.sorted(by: { $0.value.at < $1.value.at }).prefix(picks.count - keep) { picks[old.key] = nil }
        }
        SpeedyShared.defaults.set(picks.mapValues { ["id": $0.id, "at": $0.at] as [String: Any] }, forKey: key)
    }

    private static func load() -> [String: Pick] {
        let raw = SpeedyShared.defaults.dictionary(forKey: key) as? [String: [String: Any]] ?? [:]
        return raw.compactMapValues { d in (d["id"] as? String).map { Pick(id: $0, at: d["at"] as? Double ?? 0) } }
    }
}
