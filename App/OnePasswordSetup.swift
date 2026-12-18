import AppKit
import SwiftUI

/// Where the first-time 1Password setup stands on this Mac. Everything but the test is checked without asking for
/// anything: whether the app and its command-line tool are there, and whether the tool can reach the app.
@MainActor
final class OnePasswordSetup: ObservableObject {
    /// Whether `op` reaches the 1Password app ("Integrate with 1Password CLI" is on).
    enum Link: Equatable { case unknown, appClosed, off, on }
    enum Test: Equatable { case idle, waiting, connected(Int), failed(String) }

    @Published private(set) var appInstalled: Bool
    @Published private(set) var toolInstalled: Bool
    @Published private(set) var link: Link
    @Published private(set) var test: Test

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

    init() {
        live = true
        appInstalled = Self.appURL != nil
        toolInstalled = OnePassword.cliPath != nil
        link = .unknown
        test = .idle
    }

    /// Fixed answers, for a picture of the window (`--snapshot-1password`).
    init(appInstalled: Bool, toolInstalled: Bool, link: Link, test: Test) {
        live = false
        self.appInstalled = appInstalled
        self.toolInstalled = toolInstalled
        self.link = link
        self.test = test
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
        if link != .on { return 3 }
        if case .connected = test { return 5 }
        return 4
    }

    func startWatching() {
        guard live else { return }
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
        guard appInstalled, toolInstalled else { if link != .unknown { link = .unknown }; return }
        guard Self.appRunning else { if link != .appClosed { link = .appClosed }; return }
        // Not while the test waits for Touch ID, and not more often than needed.
        guard !probing, test != .waiting, Date().timeIntervalSince(probedAt) > 2 else { return }
        probing = true
        Task { @MainActor in
            let reached = await OnePassword.reachesApp()
            probing = false
            probedAt = Date()
            guard test != .waiting else { return }
            let now: Link = reached ? .on : .off
            if link != now { link = now }
        }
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

    private var connected: Bool { if case .connected = setup.test { return true } else { return false } }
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
                                    : "A small free add-on made by 1Password. On the page that opens, click the first file ending in .pkg that is not a beta, open it from Downloads and click through to Install.",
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
                PermissionRow(granted: setup.link == .on, title: "Let the tool talk to 1Password",
                              detail: linkDetail,
                              buttonTitle: setup.link == .on || !setup.appInstalled ? nil : setup.link == .appClosed ? "Open 1Password" : "Open Setting",
                              number: 3, current: setup.step == 3) {
                    if setup.link == .appClosed { setup.openApp() } else { NSWorkspace.shared.open(OnePasswordSetup.developerSettings) }
                }
                PermissionRow(granted: connected, title: "Test it", detail: testDetail,
                              buttonTitle: setup.step < 4 || setup.test == .waiting ? nil : connected ? "Test Again" : "Test",
                              number: 4, current: setup.step == 4) { setup.runTest() }
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor)))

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
        switch setup.link {
        case .on: return "On. For one-touch approval, also turn on Touch ID in 1Password under Settings > Security."
        case .appClosed: return "1Password is not running. Open it and unlock it first."
        case .off, .unknown:
            return "In 1Password, go to Settings > Developer and tick “Integrate with 1Password CLI”. While you are there, turn on Touch ID under Security."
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
        window.delegate = self
        opened = window
        host.view.layoutSubtreeIfNeeded()
        window.setContentSize(host.view.fittingSize)
        window.center()
    }

    func show() {
        setup.startWatching()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// The steps are only checked while the window is up.
    func windowWillClose(_ notification: Notification) {
        setup.stopWatching()
        state?.objectWillChange.send()   // the settings card says how the setup stands
    }
}
