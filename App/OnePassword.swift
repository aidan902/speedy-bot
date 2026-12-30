import AppKit
import SwiftUI

/// 1Password on this Mac, through its command-line tool `op` with the 1Password app's CLI integration on (the app
/// asks for Touch ID or the account password; Speedy Bot never sees or stores that). Only item titles, usernames,
/// vaults and websites are listed; a password is fetched only for the item the tech picks, held in memory just long
/// enough to type it, and never logged, written or put on the clipboard.
enum OnePassword {
    struct Item: Identifiable, Hashable, Sendable {
        let id: String
        let title: String
        let username: String
        let vault: String
        let urls: [String]
    }

    enum Failure: Error {
        case notInstalled, integrationOff(String), chooseAccount, cancelled, failed(String)

        /// For the log: which failure, never the tool's own words.
        var kind: String {
            switch self {
            case .notInstalled: return "not installed"
            case .integrationOff: return "CLI integration off or app not reachable"
            case .chooseAccount: return "several accounts, none chosen"
            case .cancelled: return "not unlocked / cancelled"
            case .failed: return "failed"
            }
        }

        var message: String {
            switch self {
            case .notInstalled: return "1Password's command-line tool is not installed on this Mac"
            case .integrationOff: return "Speedy Bot could not reach the 1Password app. Open and unlock 1Password, then check Settings > Developer > Integrate with 1Password CLI"
            case .chooseAccount: return "1Password has more than one account on this Mac. Choose the one to use in Set Up 1Password"
            case .cancelled: return "1Password was not unlocked"
            case .failed(let why): return "1Password: \(why)"
            }
        }

        /// Something on this Mac still has to be set up (Set Up 1Password walks through it).
        var needsSetup: Bool {
            switch self {
            case .notInstalled, .integrationOff, .chooseAccount: return true
            case .cancelled, .failed: return false
            }
        }
    }

    /// 1Password's own app (its Touch ID / authorization prompt brings it to the front) and macOS's Touch ID sheet.
    /// Being in front because of them is part of the pick, not the tech moving to another app.
    static func isAuthorizing(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        let id = (app.bundleIdentifier ?? "").lowercased()
        if id.hasPrefix("com.1password.") || id.hasPrefix("com.agilebits.onepassword") { return true }
        let path = app.executableURL?.path ?? ""
        return path.contains("LocalAuthentication") || path.hasSuffix("/SecurityAgent")
    }

    static var cliPath: String? {
        ["/opt/homebrew/bin/op", "/usr/local/bin/op"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 1Password has listed its logins for Speedy Bot on this Mac, and nothing about the setup has failed since.
    static var hasWorked: Bool { cliPath != nil && SpeedyShared.bool(SpeedyShared.onePasswordWorkedKey, default: false) }

    /// An account signed in to the 1Password app on this Mac.
    struct Account: Identifiable, Hashable, Sendable {
        let id: String
        let email: String
        let address: String
    }

    /// The accounts the 1Password app offers its tool. Asks the tech for nothing; [] while the tool cannot reach the app.
    static func accounts() async -> [Account] {
        guard let path = cliPath else { return [] }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: execute(path, ["account", "list", "--format", "json"], disclaim: true).map { accounts(from: $0.out) } ?? [])
            }
        }
    }

    static func accounts(from json: Data) -> [Account] {
        guard let rows = try? JSONSerialization.jsonObject(with: json) as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let id = row["account_uuid"] as? String, !id.isEmpty else { return nil }
            return Account(id: id, email: row["email"] as? String ?? "", address: row["url"] as? String ?? "")
        }
    }

    /// The account to use when there are several (nil: the tool's own choice). Only its id is kept.
    static var chosenAccount: String? {
        get { SpeedyShared.defaults.string(forKey: SpeedyShared.onePasswordAccountKey) }
        set { SpeedyShared.defaults.set(newValue, forKey: SpeedyShared.onePasswordAccountKey) }
    }

    private static var accountArguments: [String] { chosenAccount.map { ["--account", $0] } ?? [] }

    /// Does `op` reach the 1Password app (Integrate with 1Password CLI is on)? Asks the tech for nothing.
    static func reachesApp() async -> Bool {
        guard let path = cliPath else { return false }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let r = execute(path, ["whoami"] + accountArguments, disclaim: true)
                continuation.resume(returning: r.map { answered(status: $0.status, error: String(decoding: $0.err, as: UTF8.self)) } ?? false)
            }
        }
    }

    /// What `op whoami` says when it reaches the app: an account, that none has been approved yet ("account is not
    /// signed in"), or that there are several to choose from. With the integration off it finds no account at all.
    static func answered(status: Int32, error: String) -> Bool {
        let message = error.lowercased()
        return status == 0 || message.contains("not signed in") || message.contains("multiple accounts")
    }

    /// Logins, passwords, servers and databases across every vault the account can see.
    static func list() async throws -> [Item] {
        let out: Data
        do {
            out = try await run(["item", "list", "--categories", "Login,Password,Server,Database", "--format", "json"])
            SpeedyShared.defaults.set(true, forKey: SpeedyShared.onePasswordWorkedKey)
        } catch let failure as Failure {
            if failure.needsSetup { SpeedyShared.defaults.set(false, forKey: SpeedyShared.onePasswordWorkedKey) }
            throw failure
        }
        guard let rows = try? JSONSerialization.jsonObject(with: out) as? [[String: Any]] else { throw Failure.failed("unexpected answer") }
        return rows.compactMap { row in
            guard let id = row["id"] as? String else { return nil }
            let vault = (row["vault"] as? [String: Any])?["name"] as? String ?? ""
            let urls = (row["urls"] as? [[String: Any]] ?? []).compactMap { $0["href"] as? String }
            return Item(id: id, title: row["title"] as? String ?? "(untitled)",
                        username: row["additional_information"] as? String ?? "", vault: vault, urls: urls)
        }
    }

    struct Secrets: Sendable { let username: String; let password: String }

    /// The username and password of one item, exactly as stored (read from the item's JSON, not from `--fields`,
    /// whose CSV output quotes a value with a comma or a quote in it). The item's own password field (purpose
    /// PASSWORD, or the field with id "password") is used; an item with no such field but exactly one field labelled
    /// "password" uses that one, and one with several is refused rather than guessed.
    static func secrets(of id: String) async throws -> Secrets {
        let out = try await run(["item", "get", id, "--format", "json", "--reveal"])
        guard let item = try? JSONSerialization.jsonObject(with: out) as? [String: Any] else { throw Failure.failed("unexpected answer") }
        let fields = item["fields"] as? [[String: Any]] ?? []
        func pick(purpose: String, id: String) throws -> String {
            if let f = fields.first(where: { ($0["purpose"] as? String) == purpose }) ?? fields.first(where: { ($0["id"] as? String) == id }) {
                return f["value"] as? String ?? ""
            }
            let labelled = fields.filter { ($0["label"] as? String)?.lowercased() == id }
            if labelled.count > 1 { throw Failure.failed("that item has more than one \(id) field") }
            return labelled.first?["value"] as? String ?? ""
        }
        return Secrets(username: try pick(purpose: "USERNAME", id: "username"), password: try pick(purpose: "PASSWORD", id: "password"))
    }

    /// Runs `op` off the main thread. Its output is returned, never logged; its error text is matched, and its first
    /// line logged (op's own error words, e.g. "connecting to desktop app"; secrets only ever come on its output).
    private static func run(_ arguments: [String]) async throws -> Data {
        guard let path = cliPath else { throw Failure.notInstalled }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let result = execute(path, arguments + accountArguments, disclaim: true) else {
                    continuation.resume(throwing: Failure.failed("could not start the command-line tool"))
                    return
                }
                if result.status == 0 {
                    continuation.resume(returning: result.out)
                    return
                }
                let text = String(decoding: result.err, as: UTF8.self)
                let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                SpeedyShared.log.notice("1Password command failed (status \(result.status, privacy: .public)): \(String(firstLine.prefix(200)), privacy: .public)")
                continuation.resume(throwing: classify(text))
            }
        }
    }

    /// What op's error text means for the tech.
    static func classify(_ errorText: String) -> Failure {
        let message = errorText.lowercased()
        if message.contains("multiple accounts") { return .chooseAccount }
        if message.contains("integration") || message.contains("no accounts configured") || message.contains("connecting to desktop app")
            || message.contains("app is not running") || message.contains("operation not permitted")
            || message.contains("no account found") {   // what a blocked op says: it cannot see the app's accounts
            return .integrationOff(message)
        }
        if message.contains("cancel") || message.contains("dismissed") || message.contains("authorization") {
            return .cancelled
        }
        return .failed("the command-line tool could not answer")
    }

    /// `responsibility_spawnattrs_setdisclaim` (in libSystem since macOS 10.14; Terminal-style apps, LLDB and
    /// Chromium use it). Without it macOS counts `op` as Speedy Bot itself, and then refuses it 1Password's own data
    /// folder, where the socket to the 1Password app lives ("Speedy Bot reading another app's data": denied with no
    /// prompt). Disclaimed, `op` answers for itself, and it is made by the same developer as the 1Password app.
    private typealias SetDisclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
    private static let setDisclaim: SetDisclaim? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") else { return nil }   // RTLD_DEFAULT
        return unsafeBitCast(symbol, to: SetDisclaim.self)
    }()

    /// Starts `path` with `arguments` (stdin empty, no other open files passed on, signals as new), reads its output
    /// and error text to the end and waits for it. nil: it could not be started.
    static func execute(_ path: String, _ arguments: [String], disclaim: Bool) -> (status: Int32, out: Data, err: Data)? {
        let outPipe = Pipe(), errPipe = Pipe()
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe.fileHandleForWriting.fileDescriptor, 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe.fileHandleForWriting.fileDescriptor, 2)
        var noSignals = sigset_t(), allSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        // Only stdin/out/err reach op (CLOEXEC_DEFAULT closes every other descriptor Speedy Bot has open).
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        if disclaim, let setDisclaim { _ = setDisclaim(&attributes, 1) }

        var environment = ProcessInfo.processInfo.environment
        environment["OP_FORMAT"] = nil
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }

        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        // The parent's copies of the write ends must go, or reading to the end never ends.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        guard spawned == 0 else {
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            return nil
        }
        // Read both pipes while it runs (a big vault list fills a pipe's buffer).
        final class Box: @unchecked Sendable { var data = Data() }
        let outBox = Box()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async { outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        group.wait()   // the reader is done before its data is used
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        try? outPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForReading.close()
        // Exited normally: its exit code; killed by a signal: 128 + the signal, as a shell reports it.
        let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return (code, outBox.data, errData)
    }

    /// For `--check-1password`: can `op` reach the 1Password app when started by Speedy Bot, the old way (counted as
    /// Speedy Bot) and the way Speedy Bot uses (answering for itself)? `op whoami` asks for no unlock.
    static func connectionReport() -> [String] {
        guard let path = cliPath else { return ["op is not installed"] }
        return [false, true].map { disclaim in
            let name = disclaim ? "op on its own (used)" : "op as Speedy Bot (old)"
            guard let r = execute(path, ["whoami"], disclaim: disclaim) else { return "\(name): could not start" }
            let err = String(decoding: r.err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let reached = answered(status: r.status, error: err)
            return "\(name): \(reached ? "REACHES the 1Password app" : "CANNOT reach the 1Password app") (status \(r.status)) \(err.prefix(160))"
        }
    }

    /// Words in a ScreenConnect window title that say nothing about the machine (the tech's own ScreenConnect login
    /// must never come first because of them).
    static let titleNoise: Set<String> = ["screenconnect", "connectwise", "control", "connected", "connecting", "disconnected",
                                          "session", "sessions", "remote", "access", "support", "meeting", "guest", "host", "client", "the"]

    /// The order the search lists logins in. `hosts`: the sites the page may be on, most likely first (read off the
    /// remote browser's address bar, or this Mac's browser). Only the first, the likeliest address bar, counts: a
    /// site named in the page, a tab, a bookmark or a title bar never chooses a login. Logins saved for that address
    /// (or one inside the other, as qsys.com and my.qsys.com) first, then others on the same site, then logins whose
    /// title shares a word (3+ letters, not ScreenConnect's own) with the session's name, then A-Z.
    /// `matched`: the first one is chosen in advance: saved for that address (or one inside it), or, with no login
    /// saved for the site at all, fits the session's name. A login for another part of the same site (another
    /// customer on sharepoint.com, azurewebsites.net, myshopify.com …) is listed first but never chosen in advance.
    /// `host`: the address it was matched to (nil unless matched by address); `read`: the address read, matched or not;
    /// `savedFor`: the chosen login's own saved address when that is not exactly the one read.
    /// `preferred`: the login the tech picked last time on this machine (or one named alike); with no web address
    /// read, it comes first and is chosen (`usedPreferred`).
    /// `recent`: logins picked lately (newest first); among logins the rest says nothing about, they come first.
    static func ranked(_ items: [Item], session: String, hosts: [String] = [], preferred: String? = nil, recent: [String] = [])
        -> (items: [Item], matched: Bool, host: String?, read: String?, savedFor: String?, usedPreferred: Bool) {
        let words = Set(session.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            .filter { $0.count >= 3 && !titleNoise.contains($0) })
        func wordScore(_ item: Item) -> Int {
            // Whole words: "mac" in a session's name is "Mac Studio", not "machinery" in someone's e-mail address.
            let hay = Set((item.title + " " + item.urls.joined(separator: " ")).lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
            return words.filter { hay.contains($0) }.count
        }
        let read = hosts.first
        func score(_ item: Item) -> (Int, Int) { (read.map { siteMatch(item, host: $0) } ?? 0, wordScore(item)) }
        let scored = items.map { ($0, score($0)) }
        var lately: [String: Int] = [:]
        for (i, id) in recent.enumerated() where lately[id] == nil { lately[id] = recent.count - i }
        let sorted = scored.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            let ra = lately[a.0.id] ?? 0, rb = lately[b.0.id] ?? 0
            if ra != rb { return ra > rb }
            return a.0.title.localizedCaseInsensitiveCompare(b.0.title) == .orderedAscending
        }
        if read == nil, let preferred, let at = sorted.firstIndex(where: { $0.0.id == preferred }) {
            var order = sorted.map(\.0)
            order.insert(order.remove(at: at), at: 0)
            return (order, true, nil, nil, nil, true)
        }
        let top = sorted.first?.1 ?? (0, 0)
        let byAddress = top.0 >= 2
        let matched = byAddress || (top.0 == 0 && top.1 > 0)
        let savedFor = byAddress ? sorted.first.flatMap { item in
            item.0.urls.compactMap { host(of: $0) }.first { $0 != read && siteMatch(item.0, host: read!) >= 2 && related($0, read!) }
        } : nil
        return (sorted.map(\.0), matched, byAddress ? read : nil, read, savedFor, false)
    }

    /// One address is the other or inside it (qsys.com and my.qsys.com), not two neighbours under a shared one.
    static func related(_ a: String, _ b: String) -> Bool { a == b || a.hasSuffix("." + b) || b.hasSuffix("." + a) }

    // MARK: which site the page is on

    /// A web address's host, lower-case, without "www."; nil when it has none. It must have a dot: a search word
    /// typed into an address bar is not a site.
    static func host(of address: String) -> String? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        let hasScheme = trimmed.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*://"#, options: .regularExpression) != nil
        guard var host = URL(string: hasScheme ? trimmed : "https://" + trimmed)?.host?.lowercased(),
              host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    /// The part of a host one owner holds: "login.qsys.com" -> "qsys.com", "a.b.co.uk" -> "b.co.uk". A numeric
    /// address stays whole.
    static func siteDomain(_ host: String) -> String {
        if IPv4(host) != nil { return host }
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count > 2 else { return host }
        let secondLevel: Set<String> = ["co", "com", "net", "org", "gov", "edu", "ac", "ltd", "plc"]
        let keep = labels[labels.count - 1].count == 2 && secondLevel.contains(labels[labels.count - 2]) ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }

    /// How well a login's saved websites fit a site: 3 the same address, 2 one inside the other (qsys.com and
    /// my.qsys.com), 1 another part of the same site (two customers' a.sharepoint.com and b.sharepoint.com), 0 none.
    static func siteMatch(_ item: Item, host: String) -> Int {
        let site = siteDomain(host)
        var best = 0
        for url in item.urls {
            guard let h = self.host(of: url) else { continue }
            if h == host { return 3 }
            if related(h, host) { best = max(best, 2) } else if siteDomain(h) == site { best = max(best, 1) }
        }
        return best
    }

    /// On this Mac the Password key types only on sites with ".fm" anywhere in their name, counting its start:
    /// fm.example.com, portal.fm.example.com, radio.fm.
    static func typesLocally(onHost host: String) -> Bool { ("." + host.lowercased()).contains(".fm") }

    /// Endings of file names, which read like web addresses ("report.pdf") but are not sites.
    private static let fileEndings: Set<String> = ["png", "jpg", "jpeg", "gif", "bmp", "pdf", "txt", "log", "csv", "exe", "msi", "dll",
        "zip", "rar", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "json", "xml", "ps1", "bat", "cmd", "html", "htm", "php", "aspx",
        "cfg", "ini", "iso", "dmg", "pkg", "mp4", "mov", "mp3", "wav", "bak", "tmp", "sys", "lnk", "vbs", "reg"]
    private static let addressPattern = try! NSRegularExpression(pattern:
        #"(?i)(?<![@\w.-])(https?://)?((?:[a-z0-9-]+\.)+[a-z]{2,24}|\d{1,3}(?:\.\d{1,3}){3})(?::\d{1,5})?(/\S*)?(?![@\w])"#)

    /// The sites shown in lines of text read off a session window, most likely the remote browser's address bar
    /// first: a line that is nothing but the address (an address bar), then the higher up the better. E-mail
    /// addresses and file names are not sites. At most four.
    static func pageHosts(in lines: [SessionProbe.Line]) -> [String] {
        var found: [(host: String, whole: Bool, top: Double)] = []
        for line in lines {
            for site in sites(in: line.text) { found.append((site.host, site.whole, line.top)) }
        }
        var seen = Set<String>()
        return found.sorted { ($0.whole ? 0 : 1, $0.top) < ($1.whole ? 0 : 1, $1.top) }
            .map(\.host).filter { seen.insert($0).inserted }.prefix(4).map { $0 }
    }

    /// The sites named in one line of text read off a screen. `whole`: the line is nothing but the address, as an
    /// address bar shows it (maybe with "Not secure" or a lock read as a letter or two).
    static func sites(in line: String) -> [(host: String, whole: Bool)] {
        let text = line as NSString
        var found: [(host: String, whole: Bool)] = []
        for m in addressPattern.matches(in: line, range: NSRange(location: 0, length: text.length)) {
            let token = text.substring(with: m.range)
            guard let host = host(of: token) else { continue }
            let hasScheme = m.range(at: 1).location != NSNotFound, hasPath = m.range(at: 3).location != NSNotFound
            if !hasScheme, !hasPath, IPv4(host) == nil, let last = host.split(separator: ".").last, fileEndings.contains(String(last)) { continue }
            if host.allSatisfy({ $0.isNumber || $0 == "." }), IPv4(host) == nil { continue }   // "2.42.0": a version, not a site
            let rest = text.replacingCharacters(in: m.range, with: "").lowercased().replacingOccurrences(of: "not secure", with: "")
            found.append((host, rest.filter { $0.isLetter || $0.isNumber }.count <= 2))
        }
        return found
    }

    /// Where the remote browser's address bar is, as bands down the window (0 = top, 1 = bottom): each line that is
    /// nothing but an address, with room above and below it for the bar drawn around the text.
    static func addressBarBands(in lines: [SessionProbe.Line]) -> [ClosedRange<Double>] {
        lines.compactMap { line in
            guard sites(in: line.text).contains(where: \.whole) else { return nil }
            let room = max(line.height, 0.012)
            return (line.top - room)...(line.top + line.height + room)
        }
    }

    /// The sites in a ScreenConnect session window, read off the screen (Screen Recording permission). [] when it
    /// cannot be read.
    static func remotePageHosts(windowID: CGWindowID) async -> [String] {
        guard let lines = await SessionProbe.screenLines(windowID: windowID) else { return [] }
        let hosts = pageHosts(in: lines)
        SpeedyShared.log.notice("1Password: remote page read as \(hosts.first ?? "no site", privacy: .private)")
        return hosts
    }

    /// The page that holds the keyboard in a browser on this Mac, through accessibility (no waking needed; well under
    /// a second). It is the page around the focused element (in split view, the pane being typed in), checked against
    /// the window's own address when the browser gives one; without a page around the focus (Chrome before its page is
    /// read), the window's address. Nil when they disagree or nothing can be read.
    /// `inBrowserField`: the keyboard is in one of the browser's own fields (address bar, find bar, Arc's command bar),
    /// not on a page.
    static func browserPage(pid: pid_t) async -> (host: String?, inBrowserField: Bool) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: readBrowserPage(pid: pid))
            }
        }
    }

    private static func readBrowserPage(pid: pid_t) -> (host: String?, inBrowserField: Bool) {
        func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
            var v: AnyObject?
            return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
        }
        func element(_ v: AnyObject?) -> AXUIElement? {
            guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
            return (v as! AXUIElement)
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let window = element(attr(app, kAXFocusedWindowAttribute)) else { return (nil, false) }
        AXUIElementSetMessagingTimeout(window, 0.3)
        let document = (attr(window, "AXDocument") as? String).flatMap(host(of:))
        let focused = element(attr(app, kAXFocusedUIElementAttribute))
        // Up from the keyboard: the outermost page around it is the pane's own page (an inner one is a frame in it).
        var page: String?
        if var e = focused {
            for _ in 0..<80 {
                AXUIElementSetMessagingTimeout(e, 0.3)
                if (attr(e, kAXRoleAttribute) as? String) == "AXWebArea", let url = attr(e, "AXURL") as? URL { page = url.absoluteString }
                guard let parent = element(attr(e, kAXParentAttribute)), !CFEqual(parent, window) else { break }
                e = parent
            }
        }
        if page == nil, let focused {
            let role = attr(focused, kAXRoleAttribute) as? String ?? ""
            if ["AXTextField", "AXComboBox", "AXSearchField", "AXTextArea"].contains(role) { return (nil, true) }
        }
        if let page = page.flatMap(host(of:)) {
            if let document, document != page { return (nil, false) }   // the window and the typed-in pane disagree
            return (page, false)
        }
        return (document, false)
    }
}

/// How a login was picked in the 1Password panel.
struct PickHow: Sendable, Equatable {
    /// With Return (or Enter), for "Press Enter when I pick with Return".
    var byReturn: Bool
    /// With ⇧ held: type once the tech has clicked the box in the session (`SessionClick`), never followed by Enter.
    var onClick: Bool
}

/// True for the first caller only (whichever of two racing tasks gets there first).
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}

/// macOS 14 and later offer AutoFill in any plain text box (a code just texted to you, saved passwords) in a popup
/// over it that takes Return and the arrows: Return then filled the code into the search and typed nothing. A box
/// with a stated kind of content gets no AutoFill at all; a web address is a kind there is nothing to fill for.
private struct NoAutoFill: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) { content.textContentType(.URL) } else { content }
    }
}

/// A click on the box works the first time, even while the keyboard is elsewhere (no click just to wake it up).
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A panel that can take the keyboard (and the search box's typing) while another app stays in front.
private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// The search box over the 1Password vault that the keypad's Password key opens over a ScreenConnect session.
/// ↑ ↓ move the highlight; Return types the highlighted login with the row's first button (Password unless the tech
/// moved another there); Option-Return types the username, Tab, then the password. Esc closes.
@MainActor
final class PasswordPicker: NSObject, NSWindowDelegate {
    final class Model: ObservableObject {
        @Published var items: [OnePassword.Item] = []
        @Published var query = ""
        @Published var selection: OnePassword.Item.ID?
        @Published var status: String? = "Waiting for 1Password…"
        /// The status is about something still to set up on this Mac: the panel offers the steps.
        @Published var needsSetup = false
        /// Which site the list was matched to (or that nothing in 1Password is saved for the site read).
        @Published var note: String?
        /// What one press does on the Windows screen showing in the session (sign-in, admin prompt, lock screen).
        @Published var windowsNote: String?
        /// A row's buttons and details, left to right (right-click a button to move it; also in Settings).
        @Published var slots: [PanelSlot] = PanelSlot.order
        /// Typed keys go into the search (false: they go to the app in front, e.g. after 1Password's Touch ID prompt).
        @Published var hasKeyboard = true
        /// Where the pick is typed, in the caption ("ScreenConnect - Front Desk - Connected", "portal.fm.example.com on this Mac").
        let place: String

        init(place: String) { self.place = place }

        /// The login chosen in advance (the card says "Suggested" while it is still the one shown).
        @Published var suggested: OnePassword.Item.ID?

        /// How many of the likeliest are "Suggested" (and typed by 1–5); every other login follows them.
        static let suggestedRows = 5

        /// The first five shown: the likeliest, or the first five a search finds (1–5 type them).
        var top: [OnePassword.Item] { Array(shown.prefix(Self.suggestedRows)) }

        /// The login Return and the Password key type: the highlighted one, else the first result of a search.
        var chosen: OnePassword.Item? {
            let list = shown
            let searched = !query.trimmingCharacters(in: .whitespaces).isEmpty
            return list.first(where: { $0.id == selection }) ?? (searched ? list.first : nil)
        }

        var shown: [OnePassword.Item] {
            let q = query.trimmingCharacters(in: .whitespaces).lowercased()
            guard !q.isEmpty else { return items }
            return items.filter { item in
                [item.title, item.username, item.vault, item.urls.joined(separator: " ")].contains { $0.lowercased().contains(q) }
            }
        }
    }

    private var panel: NSPanel? {
        didSet { if (panel == nil) != (oldValue == nil) { onOpenChange?(panel != nil) } }
    }
    /// Opens the step-by-step 1Password setup.
    var onSetUp: (() -> Void)?
    /// Told whenever the search opens or closes (true: it is up now).
    var onOpenChange: ((Bool) -> Void)?
    private var model: Model?
    private var keyMonitor: Any?
    /// Return was pressed; its pick waits for the key to come up.
    private var returnPending = false
    /// The app the pick is typed into (the session, or the browser).
    private var target: NSRunningApplication?
    /// What a pick does: (item, which button, how it was picked).
    private var onPick: ((OnePassword.Item, PickKind, PickHow) -> Void)?

    /// The search is up. It can hold the keyboard while ScreenConnect (or the browser) stays the app in front, so
    /// nothing that checks the front app can tell where typed keys go meanwhile.
    var isOpen: Bool { panel != nil }
    /// 1Password has not answered yet (or could not be read): there is nothing to choose from.
    var isWaiting: Bool { model.map { $0.items.isEmpty } ?? false }

    /// `place`: where the pick is typed, for the caption. `session`: the ScreenConnect window's name, whose words
    /// rank logins. `over`: the target window's frame (AppKit coordinates), to open the box over it. `hosts`: the
    /// sites the page may be on, most likely first, read while 1Password lists its logins. `target`: the app the
    /// pick is typed into, put back in front if 1Password's prompt took the front.
    /// `preferred`: the login picked last time on this machine, and the note saying so.
    func show(place: String, session: String, over: NSRect? = nil, target: NSRunningApplication? = nil,
              preferred: (id: String, note: String)? = nil,
              reading: @escaping @Sendable () async -> PageReading, onPick: @escaping (OnePassword.Item, PickKind, PickHow) -> Void) {
        close()
        self.target = target
        let model = Model(place: place)
        self.onPick = onPick
        present(model, over: over)
        // The site is read while 1Password answers (that takes longer), so it costs no waiting.
        let readingTask = Task { await reading() }
        load(model, session: session, preferred: preferred, reading: readingTask)
    }

    /// Shows the panel for `model` beside the window at `over`, with the keyboard handling.
    func present(_ model: Model, over: NSRect?) {
        self.model = model
        let view = PasswordPickerView(model: model, pick: { [weak self] item, kind in self?.pick(item, kind, how: PickHow(byReturn: false, onClick: NSEvent.modifierFlags.contains(.shift))) },
                                      takeKeyboard: { [weak self] in self?.takeKeyboard() }, close: { [weak self] in self?.close() },
                                      setUp: { [weak self] in self?.close(); self?.onSetUp?() })
        // A key press from the keypad is not a click in Speedy Bot, so macOS will not bring Speedy Bot to the front
        // for it. The search box is therefore a panel that takes the keyboard without Speedy Bot coming to the front,
        // and stays up while another app is in front (a plain panel hides itself then: the box opened unseen).
        // The screen holding most of the target window (as AppKit decides a window's screen).
        var screen = NSScreen.main
        if let frame = over {
            var most: CGFloat = 0
            for candidate in NSScreen.screens {
                let shared = candidate.frame.intersection(frame)
                let area: CGFloat = shared.isNull ? 0 : shared.width * shared.height
                if area > most { most = area; screen = candidate }
            }
        }
        let size = Self.panelSize(beside: over, visible: screen?.visibleFrame, width: Self.savedWidth)
        let panel = KeyPanel(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "1Password"
        panel.contentMinSize = NSSize(width: 420, height: 300)
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { panel.standardWindowButton(button)?.isHidden = true }
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]   // over a full-screen session too
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let hosting = FirstClickHostingView(rootView: view)
        hosting.sizingOptions = []   // the panel keeps its own size; the view does not stretch it to the screen
        panel.contentView = hosting
        panel.setContentSize(size)
        if let frame = over, let screen {
            panel.setFrameOrigin(Self.origin(beside: frame, size: size, visible: screen.visibleFrame))
        } else {
            panel.center()
        }
        self.panel = panel
        panel.orderFrontRegardless()
        panel.makeKey()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak panel] in
            MainActor.assumeIsolated {
                guard let panel, panel.isVisible else { return }
                SpeedyShared.log.notice("1Password: picker \(panel.isKeyWindow ? "has" : "does not have", privacy: .public) the keyboard")
                if !panel.isKeyWindow { Toast.show("Click the 1Password search box, then type", seconds: 2.5) }
            }
        }
        // Arrows move the selection, Return types it with the row's first button and Esc closes, wherever the keyboard
        // is in the panel.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel, let model = self.model else { return event }
            switch Int(event.keyCode) {
            case 53: self.close(); return nil   // Esc
            case 18, 19, 20, 21, 23:             // 1-5 with no search typed: that row, the suggested way
                // (`where` would bind to the last number only, so 1-4 typed into a search would pick a login.)
                guard model.query.isEmpty else { return event }
                let index = [18: 0, 19: 1, 20: 2, 21: 3, 23: 4][Int(event.keyCode)]!
                guard index < model.top.count, !event.isARepeat, !self.returnPending else { return nil }
                let kind: PickKind = event.modifierFlags.contains(.option) ? .userAndPassword : .auto
                let how = PickHow(byReturn: false, onClick: event.modifierFlags.contains(.shift))
                self.pickAfterRelease(CGKeyCode(event.keyCode), model: model, kind: kind, how: how) { model.top.indices.contains(index) ? model.top[index] : nil }
                return nil
            case 125, 126:                       // down, up
                let list = model.shown
                guard !list.isEmpty else { return nil }
                let i = list.firstIndex { $0.id == model.selection } ?? -1
                let next = event.keyCode == 125 ? min(i + 1, list.count - 1) : max(i - 1, 0)
                model.selection = list[next].id
                return nil
            case 36, 76:                         // Return, Enter
                // Repeats of a held Return, and a second press while one is pending, are swallowed here.
                if event.isARepeat || self.returnPending { return nil }
                let kind: PickKind = event.modifierFlags.contains(.option) ? .userAndPassword : PanelSlot.returnKind(in: model.slots)
                let how = PickHow(byReturn: true, onClick: event.modifierFlags.contains(.shift))
                self.pickAfterRelease(CGKeyCode(event.keyCode), model: model, kind: kind, how: how) { Self.chosen(model) }
                return nil
            default: return event
            }
        }
    }

    /// Lists 1Password's logins into `model`, ranked for the page or machine.
    private func load(_ model: Model, session: String, preferred: (id: String, note: String)?, reading readingTask: Task<PageReading, Never>) {
        Task { @MainActor in
            do {
                let items = try await OnePassword.list()
                // A site still being read gets a moment more; a slow one is not waited for.
                let read = await Self.value(of: readingTask, within: 1.5) ?? PageReading(hosts: [], windowsNote: nil)
                let ranked = OnePassword.ranked(items, session: session, hosts: read.hosts, preferred: preferred?.id, recent: PickMemory.recent())
                SpeedyShared.log.notice("1Password: \(ranked.items.count, privacy: .public) items listed\(ranked.host != nil ? ", matched to the page" : (ranked.matched ? ", one matches the session" : ""), privacy: .public)")
                guard self.model === model else { return }
                model.items = ranked.items
                // Chosen in advance only when it fits the page or the session; otherwise the tech picks or searches.
                model.selection = ranked.matched ? ranked.items.first?.id : nil
                model.suggested = model.selection
                model.note = ranked.host.map { page in "Matched to \(page)" + (ranked.savedFor.map { ", login saved for \($0)" } ?? "") }
                    ?? ranked.read.map { "Page: \($0). No login saved for this address" + (ranked.matched ? "; the one chosen fits the session's name" : ", so none is chosen") }
                    ?? (ranked.usedPreferred ? preferred?.note : nil)
                model.windowsNote = read.windowsNote
                model.status = ranked.items.isEmpty ? "No logins in 1Password" : nil
                self.takeKeyboardBack()
            } catch let failure as OnePassword.Failure {
                SpeedyShared.log.notice("1Password: list failed: \(failure.kind, privacy: .public)")
                guard self.model === model else { return }
                model.status = failure.message
                model.needsSetup = failure.needsSetup
                self.takeKeyboardBack()
            } catch {
                SpeedyShared.log.notice("1Password: list failed")
                guard self.model === model else { return }
                model.status = "1Password could not be read"
                self.takeKeyboardBack()
            }
        }
    }

    /// 1Password's Touch ID prompt takes the keyboard while it lists, and gives it back to the app in front (the
    /// session), not to this search. The list only arrives once the prompt has closed: take the keyboard back then.
    private func takeKeyboardBack() {
        // Approving 1Password's prompt leaves 1Password the app in front (its window may be over the session too):
        // the session goes back in front, as it was when the box opened. Not when the tech went to another app.
        if let target, !target.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier,
           OnePassword.isAuthorizing(NSWorkspace.shared.frontmostApplication) {
            SpeedyShared.log.notice("1Password: its prompt left it in front; the session goes back in front")
            Paster.bringBack(target)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, panel.isVisible, !panel.isKeyWindow else { return }
                self.takeKeyboard()
            }
        }
    }

    private func takeKeyboard() {
        guard let panel else { return }
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    func windowDidBecomeKey(_ notification: Notification) { model?.hasKeyboard = true }
    func windowDidResignKey(_ notification: Notification) { model?.hasKeyboard = false }

    private static func chosen(_ model: Model) -> OnePassword.Item? { model.chosen }

    /// For `--preview-password-panel`: the panel with made-up logins (never the vault), beside a stand-in window, and
    /// its window number for a picture of it.
    func previewForCheck(over: NSRect) -> Int {
        let model = Model(place: "ScreenConnect - LAB-ROOM12 - Connected")
        model.items = [OnePassword.Item(id: "a", title: "LAB-ROOM12 Local Admin", username: "LocalAdmin", vault: "Clients", urls: []),
                       OnePassword.Item(id: "b", title: "Q-SYS Reflect", username: "tech@example.com", vault: "Clients", urls: ["https://qsys.com"]),
                       OnePassword.Item(id: "c", title: "UniFi Controller", username: "admin", vault: "Network", urls: []),
                       OnePassword.Item(id: "d", title: "Microsoft 365 Admin", username: "admin@example.com", vault: "Clients", urls: []),
                       OnePassword.Item(id: "e", title: "Lobby Router", username: "admin", vault: "Network", urls: []),
                       OnePassword.Item(id: "f", title: "Front Desk PC", username: "frontdesk", vault: "Clients", urls: []),
                       OnePassword.Item(id: "g", title: "Gym Projector", username: "admin", vault: "AV", urls: []),
                       OnePassword.Item(id: "h", title: "Library Printer", username: "admin", vault: "Network", urls: []),
                       OnePassword.Item(id: "i", title: "Sanctuary Mixer", username: "operator", vault: "AV", urls: []),
                       OnePassword.Item(id: "j", title: "Vendor Portal", username: "tech@example.com", vault: "Clients", urls: [])]
        model.selection = "a"
        model.suggested = "a"
        model.status = nil
        model.note = "Used last time on LAB-ROOM12"
        model.windowsNote = WindowsPrompt.signIn(userBox: true).note
        present(model, over: over)
        return panel?.windowNumber ?? 0
    }

    /// The panel's width until the tech drags it to another (then that one), and its height when there is no
    /// window to match.
    static let panelWidth: CGFloat = 760
    static let panelHeight: CGFloat = 640
    private static let widthKey = "passwordPanelWidth"
    static var savedWidth: CGFloat {
        let w = SpeedyShared.defaults.double(forKey: widthKey)
        return w >= 420 ? CGFloat(w) : panelWidth
    }

    /// As tall as the window it types into (the list scrolls when it is longer), never taller than the screen.
    static func panelSize(beside frame: NSRect?, visible: NSRect?, width: CGFloat = panelWidth) -> NSSize {
        var height = frame?.height ?? panelHeight
        var w = max(420, width)
        if let visible { height = min(height, visible.height); w = min(w, visible.width) }   // a width saved on a bigger screen
        return NSSize(width: w, height: max(height, 360))
    }

    /// The tech dragged the panel to another width: kept for next time.
    func windowDidEndLiveResize(_ notification: Notification) {
        guard let panel else { return }
        SpeedyShared.defaults.set(Double(panel.frame.width), forKey: Self.widthKey)
    }

    /// Where the panel goes: against the right side of the window it types into, level with its top; with no room
    /// there, against its left side; with room on neither (full screen), just inside it.
    static func origin(beside frame: NSRect, size: NSSize, visible: NSRect) -> NSPoint {
        var x = frame.maxX + 6
        if x + size.width > visible.maxX { x = frame.minX - size.width - 6 }
        if x < visible.minX { x = frame.maxX - size.width - 8 }
        var y = frame.maxY - size.height
        x = max(min(x, visible.maxX - size.width), visible.minX)   // wider than the screen: its left edge stays on it
        y = min(max(y, visible.minY), visible.maxY - size.height)
        return NSPoint(x: x, y: y)
    }

    /// Picks once `key` is up: the panel keeps the keyboard until then, since the session stays the app in front and
    /// would otherwise get the held key's repeats once the panel closed. A click on a row lands meanwhile.
    private func pickAfterRelease(_ key: CGKeyCode, model: Model, kind: PickKind, how: PickHow,
                                  choose: @escaping @MainActor () -> OnePassword.Item?) {
        returnPending = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline, CGEventSource.keyState(.hidSystemState, key: key) || CGEventSource.keyState(.combinedSessionState, key: key) {
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard self.model === model else { return }
            self.returnPending = false
            if let item = choose() {
                self.pick(item, kind, how: how)
            } else {
                NSSound.beep()   // nothing chosen yet
            }
        }
    }

    /// The Password key pressed again while the box is up: type the chosen login's password, as Return does.
    /// False when nothing is chosen yet.
    func pickChosen() -> Bool {
        guard let model, let item = Self.chosen(model) else { return false }
        pick(item, .auto, how: PickHow(byReturn: false, onClick: false))
        return true
    }

    /// A task's value if it has one within `seconds`, else nil (the task is left to finish on its own).
    private static func value<T: Sendable>(of task: Task<T, Never>, within seconds: Double) async -> T? {
        let once = OnceFlag()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            Task { let v = await task.value; if once.claim() { continuation.resume(returning: v) } }
            Task { try? await Task.sleep(for: .seconds(seconds)); if once.claim() { continuation.resume(returning: nil) } }
        }
    }

    private func pick(_ item: OnePassword.Item, _ kind: PickKind, how: PickHow) {
        let onPick = self.onPick
        close()
        onPick?(item, kind, how)
    }

    func close() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        returnPending = false
        panel?.delegate = nil
        panel?.close()
        panel = nil
        model = nil
        onPick = nil
    }

    func windowWillClose(_ notification: Notification) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        returnPending = false
        panel = nil
        model = nil
        onPick = nil
    }
}

private struct PasswordPickerView: View {
    /// The footer's word on Enter after the password, as chosen in Settings (nothing when it is never pressed).
    static var enterNote: String {
        switch PasswordEnter.current {
        case .never: return ""
        case .afterReturn: return "Return also presses Enter after the password.  "
        case .always: return "Enter is pressed after the password.  "
        }
    }

    @ObservedObject var model: PasswordPicker.Model
    let pick: (OnePassword.Item, PickKind) -> Void
    let takeKeyboard: () -> Void
    var close: () -> Void = {}
    var setUp: () -> Void = {}
    @FocusState private var searchFocused: Bool
    @State private var hovered: OnePassword.Item.ID?

    /// "LAB-ROOM12" out of the session's title; a page's own place as it is.
    private var placeName: String {
        PickMemory.machine(fromTitle: model.place).map { $0 == model.place.uppercased() ? model.place : $0 } ?? model.place
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The search bar, as 1Password draws it.
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.system(size: 16)).foregroundStyle(.secondary)
                    TextField("Search in 1Password", text: $model.query)
                        .textFieldStyle(.plain).font(.system(size: 17))
                        .modifier(NoAutoFill())
                        .focused($searchFocused)
                        .onChange(of: model.query) { _ in
                            // Typing a search highlights its first result; clearing it highlights nothing.
                            model.selection = model.query.trimmingCharacters(in: .whitespaces).isEmpty ? nil : model.shown.first?.id
                        }
                }
                .padding(.horizontal, 12).frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.07)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(searchFocused ? 0.28 : 0.12), lineWidth: 1))
                Button(action: close) {
                    Text("Close").font(.system(size: 14, weight: .medium)).padding(.horizontal, 12).frame(height: 34)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain).help("Close (Esc)")
            }
            if !model.hasKeyboard {
                Button(action: takeKeyboard) {
                    Label("Keys are going to the session. Click here to search", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
            if model.status == nil, let windows = model.windowsNote {
                // A boxed note, like 1Password's own suggestions.
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.desktopcomputer").font(.system(size: 18)).foregroundStyle(Color.accentColor)
                    Text(windows).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor.opacity(0.45), lineWidth: 1))
            }
            if model.status == nil, let note = model.note, model.query.isEmpty {
                Label(note, systemImage: note.hasPrefix("Matched") || note.hasPrefix("Used") ? "checkmark.circle.fill" : "info.circle")
                    .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(note.hasPrefix("Matched") || note.hasPrefix("Used") ? Color.green : Color.secondary)
            }
            if let status = model.status {
                VStack(spacing: 10) {
                    Image(systemName: "key.fill").font(.system(size: 28)).foregroundStyle(.secondary)
                    Text(status).font(.system(size: 16)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if model.needsSetup {
                        Button("Set Up 1Password…", action: setUp).controlSize(.large).buttonStyle(.borderedProminent).padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.shown.isEmpty {
                Text("Nothing in 1Password matches").font(.system(size: 16)).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { viewport in
                    ScrollViewReader { proxy in
                        // Sideways too: dragged narrower than a row, the panel scrolls rather than squeezing it.
                        ScrollView([.vertical, .horizontal]) {
                            LazyVStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(model.shown.enumerated()), id: \.element.id) { index, item in
                                    if index == 0 {
                                        header(model.query.isEmpty ? "SUGGESTED FOR \(placeName.uppercased())" : "\(model.shown.count) FOUND")
                                    } else if index == PasswordPicker.Model.suggestedRows, model.query.isEmpty {
                                        header("ALL LOGINS").padding(.top, 10)
                                    }
                                    row(item, number: index < PasswordPicker.Model.suggestedRows ? index + 1 : nil).id(item.id)
                                }
                            }
                            .padding(.trailing, 4)
                            // Less the vertical scroll bar's room, so a sideways bar only shows when a row does not fit.
                            .frame(width: max(Self.rowWidth, viewport.size.width - 18), alignment: .leading)
                        }
                        .onChange(of: model.selection) { id in if let id { withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id) } } }
                    }
                }
            }
            Text("Click a login to type it (on a Windows sign-in: the username, Tab, the password, Enter).  1–5 type the suggestions.  ↑↓ then Return: \(PanelSlot.returnKind(in: model.slots).title).  ⌥ adds the username.  ⇧ waits for you to click the box in the session.  \(Self.enterNote)Esc closes.")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.ultraThickMaterial)
        .ignoresSafeArea()   // no empty strip where the hidden title bar is
        .onAppear { searchFocused = true }
    }

    private func header(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            .padding(.leading, 4).padding(.bottom, 2)
    }

    /// A tile with the login's first letter, in a colour of its own (no web icons: nothing is fetched).
    private func tile(_ item: OnePassword.Item, selected: Bool) -> some View {
        let source = item.urls.first.flatMap(OnePassword.host(of:)) ?? item.title
        let letter = source.first(where: { $0.isLetter || $0.isNumber }).map { String($0).uppercased() } ?? "•"
        let palette: [Color] = [.blue, .indigo, .purple, .pink, .orange, .teal, .green, .red, .cyan, .brown]
        let colour = palette[abs(source.lowercased().unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }) % palette.count]
        return Text(letter).font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
            .frame(width: 38, height: 38)
            .background(RoundedRectangle(cornerRadius: 9).fill(colour.gradient))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(.white.opacity(selected ? 0.6 : 0), lineWidth: 1))
    }

    /// The narrowest a row is drawn: the three buttons, the number, the tile and room for a title.
    static let rowWidth: CGFloat = 580

    private func row(_ item: OnePassword.Item, number: Int?) -> some View {
        let selected = item.id == model.selection
        return HStack(spacing: 12) {
            // In the tech's order: by default Password, the login's details, Username, Username + Password.
            ForEach(model.slots, id: \.self) { slot in
                if let kind = slot.kind {
                    action(kind, slot, item, selected)
                } else {
                    HStack(spacing: 12) {
                        Text(number.map(String.init) ?? "").font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(selected ? Color.white.opacity(0.8) : Color.secondary).frame(width: 14)
                        tile(item, selected: selected)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                                .foregroundStyle(selected ? Color.white : Color.primary)
                            Text(item.username.isEmpty ? item.vault : item.username).font(.system(size: 13)).lineLimit(1)
                                .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 10).frame(height: 60)
        .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Color.accentColor : (hovered == item.id ? Color.primary.opacity(0.07) : .clear)))
        .contentShape(Rectangle())
        .onHover { inside in hovered = inside ? item.id : (hovered == item.id ? nil : hovered) }
        // The row itself types it the suggested way (on a Windows sign-in: user, Tab, password, Enter).
        .onTapGesture { pick(item, NSEvent.modifierFlags.contains(.option) ? .userAndPassword : .auto) }
        .help("Click to type it" + (model.windowsNote == nil ? " (the password)" : " the way the Windows screen asks"))
    }

    private func action(_ kind: PickKind, _ slot: PanelSlot, _ item: OnePassword.Item, _ onBlue: Bool) -> some View {
        let at = model.slots.firstIndex(of: slot) ?? 0
        // The first button is what Return presses: on the highlighted row it stands out, as a default button does.
        let isReturn = model.slots.first(where: { $0.kind != nil }) == slot
        return Button { pick(item, kind) } label: {
            Text(kind.title).font(.system(size: 13, weight: onBlue && isReturn ? .semibold : .medium)).lineLimit(1).fixedSize()
                .padding(.horizontal, 10).frame(height: 30)
                .foregroundStyle(onBlue ? Color.white : Color.primary)
                .background(RoundedRectangle(cornerRadius: 7).fill(onBlue ? Color.white.opacity(isReturn ? 0.38 : 0.22) : Color.primary.opacity(0.09)))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white.opacity(onBlue && isReturn ? 0.75 : 0), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(kind.help + (isReturn ? "  (Return)" : "") + "  (right-click to move this button)")
        .contextMenu {
            Button("Move Left") { move(slot, by: -1) }.disabled(at == 0)
            Button("Move Right") { move(slot, by: 1) }.disabled(at == model.slots.count - 1)
        }
    }

    private func move(_ slot: PanelSlot, by step: Int) {
        model.slots = PanelSlot.moved(slot, by: step, in: model.slots)
        PanelSlot.order = model.slots
    }
}
