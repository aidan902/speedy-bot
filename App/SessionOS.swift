import AppKit

/// What a ScreenConnect session's remote machine runs: Mac shortcuts become Windows ones only over Windows.
enum RemoteOS: String, Sendable {
    case windows, mac

    var name: String { self == .windows ? "Windows" : "Mac" }

    /// Read off the session window's screen. nil when the screen does not say (a lock screen looks much the same on
    /// both; anything full screen). A Windows machine taken for a Mac is the costly mistake (⌘ reaches it as the
    /// Windows key), so Windows is looked for first and a Mac is only believed on signs Windows never shows.
    static func classify(_ lines: [SessionProbe.Line]) -> RemoteOS? {
        func squash(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }
        let squashed = lines.map { squash($0.text) }
        // Windows: its sign-in, admin prompt, Ctrl+Alt+Delete or PIN screen, its taskbar clock's date in the bottom
        // corner, or the taskbar's search box.
        // (With a web address showing, a "sign-in" is a page in a browser, on a Mac just as well.)
        if let prompt = WindowsPrompt.showing(in: lines), prompt != .lockScreen { return .windows }
        let date = #"^(\d{1,2}[/.-]\d{1,2}[/.-]\d{2,4}|\d{4}[/.-]\d{1,2}[/.-]\d{1,2})$"#
        if lines.contains(where: { $0.top > 0.85 && $0.text.trimmingCharacters(in: .whitespaces).range(of: date, options: .regularExpression) != nil }) {
            return .windows
        }
        if squashed.contains(where: { $0 == "typeheretosearch" || $0 == "recyclebin" }) { return .windows }
        // A Mac's lock screen: its own words for the password field ("Enter Password" alone counts only as a line
        // of its own low on a screen with a bare clock and a weekday date: Microsoft's sign-in page says it too).
        if squashed.contains(where: { $0.contains("touchidorenterpassword") || $0 == "swipeuptounlock" }) { return .mac }
        let clock = lines.contains { $0.text.trimmingCharacters(in: .whitespaces).range(of: #"^\d{1,2}:\d{2}$"#, options: .regularExpression) != nil }
        let weekday = squashed.contains { l in ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"].contains { l.hasPrefix($0) } }
        if clock, weekday, lines.contains(where: { $0.top > 0.6 && squash($0.text) == "enterpassword" }),
           !squashed.contains(where: { $0.contains("microsoft") || $0.contains("forgot") || $0.contains("signin") || $0.contains("bitlocker") }) {
            return .mac
        }
        // A Mac's menu-bar clock, top right: "Thu Dec 17 1:11 PM" (or "Thu 17 Dec 13:11"). Windows keeps its clock at
        // the bottom, as a time over a date.
        let weekdays = "(mon|tue|wed|thu|fri|sat|sun)", months = "(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)"
        let menuClock = "^\(weekdays)\\s+(\(months)\\s+\\d{1,2}|\\d{1,2}\\s+\(months))\\s+\\d{1,2}:\\d{2}(\\s*[ap]\\.?m\\.?)?$"
        if lines.contains(where: { $0.top < 0.08 && $0.text.trimmingCharacters(in: .whitespaces).lowercased().range(of: menuClock, options: .regularExpression) != nil }) {
            return .mac
        }
        // A Mac's menu bar: Finder's own name in it. (File, View and Help alone are any Windows console's menus.)
        var menu = Set<String>()
        for line in lines where line.top < 0.08 {
            for word in line.text.lowercased().split(whereSeparator: { !$0.isLetter }) { menu.insert(String(word)) }
        }
        let menuWords: Set<String> = ["file", "edit", "view", "go", "window", "help"]
        if menu.contains("finder"), menu.intersection(menuWords).count >= 2 { return .mac }
        return nil
    }
}

/// Which machines are Windows and which are Macs, by session name: read off the screen the first time, or set by the
/// tech from the menu bar (which always wins). Kept on this Mac. Read from the key taps' thread, so it locks.
final class SessionOSBook: @unchecked Sendable {
    static let shared = SessionOSBook()

    private static let key = "sessionOSByMachine"
    private static let keep = 500
    struct Entry: Sendable { let os: RemoteOS; let byTech: Bool; let at: Double }

    private let lock = NSLock()
    private var entries: [String: Entry]

    private init() {
        let raw = SpeedyShared.defaults.dictionary(forKey: Self.key) as? [String: [String: Any]] ?? [:]
        entries = raw.compactMapValues { d in
            (d["os"] as? String).flatMap(RemoteOS.init(rawValue:)).map { Entry(os: $0, byTech: d["byTech"] as? Bool ?? false, at: d["at"] as? Double ?? 0) }
        }
    }

    /// What a machine is, when known.
    func entry(machine: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return entries[machine]
    }

    /// What the machine behind a session window title is. nil until known: then keys go to it as they always did
    /// (a guess either way does harm: a Mac taken for Windows gets ⌘S for ⌘Space, Windows taken for a Mac gets the
    /// Windows key pressed alone).
    func os(forTitle title: String) -> RemoteOS? {
        guard let machine = PickMemory.machine(fromTitle: title) else { return nil }
        return entry(machine: machine)?.os
    }

    /// Remembers what a machine is. One read off the screen never overrides the tech's own choice.
    func set(_ os: RemoteOS, machine: String, byTech: Bool) {
        lock.lock()
        if !byTech, entries[machine]?.byTech == true { lock.unlock(); return }
        entries[machine] = Entry(os: os, byTech: byTech, at: Date().timeIntervalSince1970)
        if entries.count > Self.keep {
            for old in entries.sorted(by: { $0.value.at < $1.value.at }).prefix(entries.count - Self.keep) { entries[old.key] = nil }
        }
        let saved = entries.mapValues { ["os": $0.os.rawValue, "byTech": $0.byTech, "at": $0.at] as [String: Any] }
        lock.unlock()
        SpeedyShared.defaults.set(saved, forKey: Self.key)
    }
}

/// Reads the session window in front once, when its machine is not known yet, and notes what it runs.
@MainActor
enum SessionOSDetector {
    /// Machines being read now, or read lately without an answer (not tried again for a minute).
    private static var tried: [String: Date] = [:]

    static func detectFrontSession() {
        guard let front = NSWorkspace.shared.frontmostApplication, FrontmostAppGate.isScreenConnect(front),
              let window = SessionWindows.all().first(where: { $0.pid == front.processIdentifier }),
              let machine = PickMemory.machine(fromTitle: window.title), SessionOSBook.shared.entry(machine: machine) == nil else { return }
        if let last = tried[machine], Date().timeIntervalSince(last) < 60 { return }
        tried[machine] = Date()
        let windowID = window.windowID
        Task {
            guard let lines = await SessionProbe.screenLines(windowID: windowID), let os = RemoteOS.classify(lines) else {
                SpeedyShared.log.notice("session OS: could not tell from the screen yet; keys go to it unchanged until known")
                return
            }
            SessionOSBook.shared.set(os, machine: machine, byTech: false)
            tried[machine] = nil
            SpeedyShared.log.notice("session OS: read as \(os.name, privacy: .public) off the screen")
        }
    }
}
