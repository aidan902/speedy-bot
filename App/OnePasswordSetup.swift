import AppKit
import SwiftUI

/// Where the first-time 1Password setup stands on this Mac. Everything but the test is checked without asking for
/// anything: whether the app and its command-line tool are there, and whether the tool can reach the app.
@MainActor
final class OnePasswordSetup: ObservableObject {
    /// Whether `op` reaches the 1Password app ("Integrate with 1Password CLI" is on).
    enum Link: Equatable { case unknown, appClosed, off, on }
    enum Test: Equatable {
        case idle, waiting, connected(Int), failed(String)
        /// How many logins a test that worked found.
        var count: Int? { if case .connected(let n) = self { return n } else { return nil } }
    }

    @Published private(set) var appInstalled: Bool
    @Published private(set) var toolInstalled: Bool
    @Published private(set) var link: Link
    @Published private(set) var test: Test
    /// The accounts in the 1Password app; with several, the tech says which one to use.
    @Published private(set) var accounts: [OnePassword.Account]
    @Published private(set) var account: String?
    /// Told when a test has ended: the settings card and the first-run window say how the setup stands.
    var onTested: (() -> Void)?

    private var timer: Timer?
    private var probing = false
    private var probedAt = Date.distantPast
    private let live: Bool

    static let appBundleID = "com.1password.1password"
    static let appDownload = URL(string: "https://1password.com/downloads/mac")!
    static let toolDownload = URL(string: "https://app-updates.agilebits.com/product_history/CLI2")!
    /// 1Password's own documented link to its Developer settings.
    static let developerSettings = URL(string: "onepassword://settings/developers")!
    static let homebrewCommand = "brew install --cask 1password-cli"
    /// Every step at once, in Terminal (scripts/setup-1password.sh, attached to each release).
    static let terminalCommand = "curl -fsSL https://github.com/aidan902/speedy-bot/releases/latest/download/setup-1password.sh | bash"

    init() {
        live = true
        appInstalled = Self.appURL != nil
        toolInstalled = OnePassword.cliPath != nil
        link = .unknown
        test = .idle
        accounts = []
        account = OnePassword.chosenAccount
    }

    /// Fixed answers, for a picture of the window (`--snapshot-1password`).
    init(appInstalled: Bool, toolInstalled: Bool, link: Link, test: Test, accounts: [OnePassword.Account] = []) {
        live = false
        self.appInstalled = appInstalled
        self.toolInstalled = toolInstalled
        self.link = link
        self.test = test
        self.accounts = accounts
        account = nil
    }

    static var appURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: appBundleID) }
    static var appRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: appBundleID).isEmpty }
    static var hasHomebrew: Bool {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].contains { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The step the tech is on: the first one not done (5: all done).
    var step: Int {
        if !appInstalled { return 1 }
        if !toolInstalled { return 2 }
        if !linked { return 3 }
        if case .connected = test { return 5 }
        return 4
    }

    /// Several accounts and none chosen yet. (Not asked of a tech it already works for.)
    var needsAccount: Bool { accounts.count > 1 && account == nil && test.count == nil && !(live && OnePassword.hasWorked) }
    var linked: Bool { link == .on && !needsAccount }
    /// The test can always be tried once there is something to test: when a step cannot tick by itself, its answer says why.
    var canTest: Bool { appInstalled && toolInstalled && link != .appClosed && test != .waiting && !needsAccount }

    func choose(_ id: String?) {
        guard live, account != id else { return }
        OnePassword.chosenAccount = id
        account = id
        if test != .waiting { test = .idle }
    }

    func startWatching() {
        guard live else { return }
        // An earlier "Connected" counts only while nothing has failed since.
        if test.count != nil, !OnePassword.hasWorked { test = .idle }
        refresh()
        timer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stopWatching() {
        timer?.invalidate()
        timer = nil
    }

    private func refresh() {
        if appInstalled != (Self.appURL != nil) { appInstalled.toggle() }
        if toolInstalled != (OnePassword.cliPath != nil) { toolInstalled.toggle() }
        guard appInstalled, toolInstalled else { set(.unknown); return }
        guard Self.appRunning else { set(.appClosed); return }
        // Not while the test waits for Touch ID, and not more often than needed.
        guard !probing, test != .waiting, Date().timeIntervalSince(probedAt) > 2 else { return }
        probing = true
        Task { @MainActor in
            let found = await OnePassword.accounts()
            // An account chosen earlier and since removed from 1Password would fail every time.
            if let account, !found.isEmpty, !found.contains(where: { $0.id == account }) { choose(nil) }
            if accounts != found { accounts = found }
            let reached = await OnePassword.reachesApp()
            probing = false
            probedAt = Date()
            guard test != .waiting else { return }
            set(reached ? .on : .off)
        }
    }

    private func set(_ now: Link) {
        if link != now { link = now }
        // "Connected" is not left standing once 1Password can no longer be reached.
        if now != .on, test.count != nil { test = .idle }
    }

    /// Lists the logins once, as the panel does. 1Password asks the tech for Touch ID or their password.
    func runTest() {
        guard live, test != .waiting else { return }
        test = .waiting
        Task { @MainActor in
            do {
                let items = try await OnePassword.list()
                test = .connected(items.count)
                link = .on
                SpeedyShared.log.notice("1Password setup: connected")
            } catch let failure as OnePassword.Failure {
                SpeedyShared.log.notice("1Password setup: \(failure.kind, privacy: .public)")
                if case .integrationOff = failure { link = .off }
                test = .failed(failure.message)
            } catch {
                test = .failed("1Password could not be read")
            }
            probedAt = Date()
            onTested?()
        }
    }

    func openApp() {
        guard let url = Self.appURL else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    /// One line for the settings card.
    static func summary(app: Bool, tool: Bool, worked: Bool) -> String {
        if !app { return "Not set up yet: 1Password for Mac is not installed." }
        if !tool { return "Not set up yet: 1Password's command-line tool is missing." }
        return worked ? "Connected." : "Not tested on this Mac yet. The steps take a couple of minutes, once per Mac."
    }
}

struct OnePasswordSetupView: View {
    @ObservedObject var setup: OnePasswordSetup
    let shortcut: () -> String
    var homebrew = OnePasswordSetup.hasHomebrew
    let onDone: () -> Void
    @State private var copied = false
    @State private var copiedTerminal = false

    private var connected: Bool { setup.test.count != nil }
    /// Help for when the steps are done but it still does not connect.
    private var showHelp: Bool {
        if case .failed = setup.test { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(LinearGradient(colors: [Color(red: 0.20, green: 0.55, blue: 1.0), Color(red: 0.06, green: 0.36, blue: 0.86)], startPoint: .top, endPoint: .bottom))
                    Image(systemName: "key.fill").font(.system(size: 20, weight: .semibold)).foregroundStyle(.white)
                }
                .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Set up 1Password").font(.title2.weight(.semibold))
                    Text("Once per Mac. Each step ticks itself when it is done.").font(.callout).foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                PermissionRow(granted: setup.appInstalled, title: "Install 1Password and sign in",
                              detail: setup.appInstalled
                                ? "Installed. Open it once and make sure your logins are there."
                                : "Get 1Password for Mac, open it and sign in to your account.",
                              buttonTitle: setup.appInstalled ? "Open 1Password" : "Download", number: 1, current: setup.step == 1) {
                    if setup.appInstalled { setup.openApp() } else { NSWorkspace.shared.open(OnePasswordSetup.appDownload) }
                }
                VStack(alignment: .leading, spacing: 6) {
                    PermissionRow(granted: setup.toolInstalled, title: "Install 1Password's command-line tool",
                                  detail: setup.toolInstalled
                                    ? "Installed."
                                    : "A small free add-on made by 1Password. On the page that opens, next to “macOS (.pkg)” at the top, click “universal”. Open the file from Downloads and click through to Install.",
                                  buttonTitle: setup.toolInstalled ? nil : "Download", number: 2, current: setup.step == 2) {
                        NSWorkspace.shared.open(OnePasswordSetup.toolDownload)
                    }
                    if !setup.toolInstalled, homebrew {
                        Button(copied ? "Copied. Paste it into Terminal" : "Or copy the Homebrew command") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(OnePasswordSetup.homebrewCommand, forType: .string)
                            copied = true
                        }
                        .buttonStyle(.link).font(.caption).padding(.leading, 32)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    PermissionRow(granted: setup.linked, title: "Let the tool talk to 1Password",
                                  detail: linkDetail,
                                  buttonTitle: setup.link == .on || !setup.appInstalled ? nil : setup.link == .appClosed ? "Open 1Password" : "Open Setting",
                                  number: 3, current: setup.step == 3) {
                        if setup.link == .appClosed { setup.openApp() } else { NSWorkspace.shared.open(OnePasswordSetup.developerSettings) }
                    }
                    if setup.accounts.count > 1 {
                        Picker("Account", selection: Binding(get: { setup.account }, set: { setup.choose($0) })) {
                            if setup.account == nil { Text(setup.needsAccount ? "Choose…" : "The one used last").tag(String?.none) }
                            ForEach(setup.accounts) { Text([$0.email, $0.address].filter { !$0.isEmpty }.joined(separator: "  ·  ")).tag(Optional($0.id)) }
                        }
                        .font(.callout).frame(maxWidth: 400).padding(.leading, 32)
                    }
                }
                PermissionRow(granted: connected, title: "Test it", detail: testDetail,
                              buttonTitle: !setup.canTest ? nil : connected ? "Test Again" : "Test",
                              number: 4, current: setup.step == 4) { setup.runTest() }
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor)))

            if !connected, setup.step <= 3 {
                Button(copiedTerminal ? "Copied. Paste it into Terminal and press Return" : "Or do every step in Terminal: copy the command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(OnePasswordSetup.terminalCommand, forType: .string)
                    copiedTerminal = true
                }
                .buttonStyle(.link).font(.caption)
            }
            if connected {
                Label("Ready. Click into a ScreenConnect session and press \(shortcut()): your logins open beside it. Click one to type it.",
                      systemImage: "checkmark.circle.fill")
                    .font(.callout).foregroundStyle(Color.green).fixedSize(horizontal: false, vertical: true)
            } else if showHelp {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Still not connecting?").font(.callout.weight(.semibold))
                    ForEach(Self.help, id: \.self) { line in
                        HStack(alignment: .top, spacing: 6) {
                            Text("•")
                            Text(line).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }

            HStack {
                Text("Your logins stay in 1Password on this Mac. Speedy Bot reads them only to type them and never sends them anywhere else.")
                    .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Done") { onDone() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 500)
    }

    private var linkDetail: String {
        if setup.needsAccount { return "On. 1Password has \(setup.accounts.count) accounts on this Mac: choose the one your work logins are in." }
        switch setup.link {
        case .on: return "On. For one-touch approval, also turn on Touch ID in 1Password under Settings > Security."
        case .appClosed: return "1Password is not running. Open it and unlock it first."
        case .off, .unknown:
            return "In 1Password, go to Settings > Developer and tick “Integrate with 1Password CLI”. While you are there, turn on Touch ID under Security.\(setup.canTest ? " Already ticked? Press Test." : "")"
        }
    }

    private var testDetail: String {
        switch setup.test {
        case .idle: return "1Password asks whether to allow it. Approve with Touch ID or your password."
        case .waiting: return "Waiting for 1Password. Approve it in the window that comes up."
        case .connected(let n): return n == 0 ? "Connected, but this account has no logins in it." : "Connected: \(n) login\(n == 1 ? "" : "s") found."
        case .failed(let why): return why
        }
    }

    private static let help = [
        "1Password has to be open and unlocked when you test.",
        "If macOS asks to let op or Speedy Bot use data from 1Password, click Allow. If it was refused before: System Settings > Privacy & Security > Files & Folders.",
        "In 1Password, Settings > General: keep “Keep 1Password in the menu bar” on.",
        "Quit 1Password completely, open it again and unlock it, then press Test.",
    ]
}

@MainActor
final class OnePasswordSetupWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let setup = OnePasswordSetup()
    private weak var state: AppState?

    init(state: AppState) {
        self.state = state
        weak var opened: NSWindow?
        let view = OnePasswordSetupView(setup: setup, shortcut: { [weak state] in state?.passwordShortcutLabel ?? "" }, onDone: { opened?.close() })
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        window = NSWindow(contentViewController: host)
        super.init()
        window.styleMask = [.titled, .closable]
        window.title = "Set Up 1Password"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]   // over a full-screen session too
        window.delegate = self
        opened = window
        setup.onTested = { [weak state] in state?.objectWillChange.send() }
        host.view.layoutSubtreeIfNeeded()
        window.setContentSize(host.view.fittingSize)
        window.center()
    }

    func show() {
        setup.startWatching()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()   // a keypad press does not let Speedy Bot come forward: never behind the session
    }

    var isOpen: Bool { window.isVisible }

    /// The steps are only checked while the window is up.
    func windowWillClose(_ notification: Notification) {
        setup.stopWatching()
        state?.objectWillChange.send()   // the settings card says how the setup stands
    }
}
