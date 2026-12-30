import AppKit
import Carbon.HIToolbox
import Combine
import ServiceManagement
import WidgetKit

/// Off, on, or on only while a ScreenConnect session is open.
enum MasterMode: String, CaseIterable, Identifiable {
    case off, on, auto
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: return "Off"
        case .on: return "On"
        case .auto: return "Auto"
        }
    }
}

/// The switches, where they are stored, and what turns on and off when they change.
/// Settings live in the app group so the Control Center control can flip the master switch.
@MainActor
final class AppState: ObservableObject {
    /// Off / On / Auto. Auto means "only while a ScreenConnect session is open".
    @Published var mode: MasterMode {
        didSet {
            if mode != .off { SpeedyShared.defaults.set(mode.rawValue, forKey: SpeedyShared.lastOnModeKey) }
            if mode != oldValue { publishState() }
            guard !reloading, mode != oldValue else { return }
            SpeedyShared.defaults.set(mode.rawValue, forKey: SpeedyShared.modeKey)
            SpeedyShared.defaults.set(mode != .off, forKey: SpeedyShared.enabledKey)   // what the Control Center control shows
            apply()
            reloadControl()
        }
    }
    /// A ScreenConnect session client is running on this Mac.
    @Published private(set) var screenConnectOpen = false
    private var sessionClosedAt = Date.distantPast
    /// In Auto, the last screenshot of a session is usually pasted AFTER the session is closed. So when the
    /// session goes away, the screenshot features stay up while a screenshot is waiting (and for a few seconds
    /// regardless, because the corner preview can still be holding the last one back).
    private var lingering: Bool {
        mode == .auto && !screenConnectOpen && (armed || Date().timeIntervalSince(sessionClosedAt) < 12)
    }
    /// Not switched off (the options are usable). Whether anything is actually running is `active`.
    var masterEnabled: Bool { mode != .off }
    /// Speedy Bot is doing its job right now.
    var active: Bool { mode == .on || (mode == .auto && screenConnectOpen) }
    @Published var screenshotPaste: Bool { didSet { changed(SpeedyShared.screenshotPasteKey, screenshotPaste) } }
    @Published var remoteTyping: Bool { didSet { changed(SpeedyShared.remoteTypingKey, remoteTyping) } }
    @Published var fastTyping: Bool { didSet { changed(SpeedyShared.fastTypingKey, fastTyping) } }
    /// Keep a copy of every screenshot under SpeedyBot Documentation, filed by incident number.
    @Published var saveScreenshots: Bool { didSet { changed(SpeedyShared.saveScreenshotsKey, saveScreenshots) } }
    /// Leave the system's screenshot behaviour alone (saved file, corner preview) and use the saved file.
    @Published var keepNormalScreenshots: Bool { didSet { changed(SpeedyShared.keepNormalScreenshotsKey, keepNormalScreenshots) } }
    /// What makes a waiting screenshot go into ChatGPT.
    @Published var pasteTrigger: PasteTrigger {
        didSet {
            guard !reloading else { return }
            SpeedyShared.defaults.set(pasteTrigger.rawValue, forKey: SpeedyShared.pasteTriggerKey)
            apply()
        }
    }
    /// In the pointer-rest mode, a screenshot that has waited longer than `staleAfterSeconds` needs a double-click.
    @Published var staleDoubleClick: Bool { didSet { changed(SpeedyShared.staleDoubleClickKey, staleDoubleClick) } }
    @Published var staleAfterSeconds: Int {
        didSet {
            guard !reloading, staleAfterSeconds != oldValue else { return }
            SpeedyShared.defaults.set(staleAfterSeconds, forKey: SpeedyShared.staleAfterKey)
            apply()
        }
    }
    /// One shortcut captures the whole ScreenConnect session window.
    @Published var captureWindow: Bool { didSet { changed(SpeedyShared.captureWindowKey, captureWindow) } }
    /// ⌘Space and ⌘Tab go to the remote machine while the pointer is over the ScreenConnect session.
    @Published var sessionShortcuts: Bool { didSet { changed(SpeedyShared.sessionShortcutsKey, sessionShortcuts) } }
    /// Which of the two: ⌘Space (Spotlight), ⌘Tab (the app switcher, with ⇧⌘Tab to go back).
    @Published var sessionSpotlight: Bool { didSet { sessionShortcutTicked(SpeedyShared.sessionSpotlightKey, sessionSpotlight) } }
    @Published var sessionAppSwitcher: Bool { didSet { sessionShortcutTicked(SpeedyShared.sessionAppSwitcherKey, sessionAppSwitcher) } }
    /// Computer paste: ⌘V in a ScreenConnect session window types this Mac's clipboard there (as ⇧⌘V does).
    @Published var computerPaste: Bool { didSet { changed(SpeedyShared.computerPasteKey, computerPaste) } }
    /// Over a Windows session, Mac shortcuts become Windows ones: ⌘C is Ctrl+C, ⌘Tab is Alt+Tab, ⌘Q is Alt+F4…
    @Published var sessionWindowsKeys: Bool { didSet { sessionShortcutTicked(SpeedyShared.sessionWindowsKeysKey, sessionWindowsKeys) } }
    /// Why those shortcuts are not reaching the session, when they are not (shown under the switch).
    @Published private(set) var sessionShortcutsNote: String?
    /// "⌘Space and ⌘Tab", or the one of them that is ticked.
    var sessionShortcutsLabel: String {
        switch (sessionSpotlight, sessionAppSwitcher) {
        case (true, false): return "⌘Space"
        case (false, true): return "⌘Tab"
        default: return "⌘Space and ⌘Tab"
        }
    }
    /// What the switch does, in a sentence, for the shortcuts that are ticked.
    var sessionShortcutsDetail: String {
        switch (sessionSpotlight, sessionAppSwitcher) {
        case (true, false): return "With the pointer over a remote session, ⌘Space goes to the remote machine: on a Mac, Spotlight opens there, not here. With the pointer anywhere else it works on this Mac as always."
        case (false, true): return "With the pointer over a remote session, ⌘Tab goes to the remote machine: on a Mac, the app switcher opens there, not here. With the pointer anywhere else it works on this Mac as always."
        default: return "With the pointer over a remote session, these go to the remote machine: on a Mac, Spotlight and the app switcher open there, not here. With the pointer anywhere else they work on this Mac as always."
        }
    }
    /// Install new versions automatically, and whether beta versions count as new versions.
    @Published var autoUpdate: Bool { didSet { changed(SpeedyShared.autoUpdateKey, autoUpdate) } }
    @Published var betaUpdates: Bool { didSet { changed(SpeedyShared.betaUpdatesKey, betaUpdates) } }
    private(set) lazy var updater = Updater(state: self)
    /// The tech's own shortcut for that capture (nil = the standard ⌘⇧2).
    @Published private(set) var captureShortcut: HotKeySpec?
    /// A screenshot taken while in a ScreenConnect session is pasted into the chat and sent straight away.
    @Published var autoSendFromSession: Bool { didSet { changed(SpeedyShared.autoSendFromSessionKey, autoSendFromSession) } }
    /// Auto LLM: a screenshot goes to whichever of the ticked chat apps the pointer was last over.
    @Published var autoMCP: Bool { didSet { changed(SpeedyShared.autoMCPKey, autoMCP) } }
    /// Window captures (⇧⌘2) go straight into the LLM's message box, not sent, so several can go in one message.
    @Published var multiCapture: Bool { didSet { changed(SpeedyShared.multiCaptureKey, multiCapture) } }
    /// The chat apps a screenshot may be pasted into. Always at least one.
    @Published var pasteTargets: Set<PasteTarget> {
        didSet {
            if pasteTargets.isEmpty { pasteTargets = oldValue.isEmpty ? [.chatGPT] : oldValue; return }
            guard !reloading, pasteTargets != oldValue else { return }
            SpeedyShared.defaults.set(PasteTarget.allCases.filter(pasteTargets.contains).map(\.rawValue), forKey: SpeedyShared.pasteTargetsKey)
            apply()
        }
    }
    var pasteTargetNames: String { PasteTarget.names(pasteTargets) }
    /// Which chat app is chosen first when several are open and none was just used (or Auto LLM is off).
    @Published var chatPriority: [PasteTarget] {
        didSet {
            guard !reloading, chatPriority != oldValue else { return }
            SpeedyShared.defaults.set(chatPriority.map(\.rawValue), forKey: SpeedyShared.chatPriorityKey)
            apply()
        }
    }
    /// Where Grok is chosen first: its own app or grok.com in one of the browsers.
    @Published var placePriority: [String] {
        didSet {
            guard !reloading, placePriority != oldValue else { return }
            SpeedyShared.defaults.set(placePriority, forKey: SpeedyShared.browserPriorityKey)
            apply()
        }
    }

    /// Moves one entry of a priority order up one place.
    func raisePriority<T: Equatable>(_ item: T, in order: inout [T]) {
        guard let i = order.firstIndex(of: item), i > 0 else { return }
        order.swapAt(i, i - 1)
    }
    /// The shortcut for the keyboard-shortcut paste trigger (nil until the tech records one).
    @Published private(set) var pasteShortcut: HotKeySpec?
    /// The tech's own shortcut for typing into a session (nil = the standard ⌘⇧V).
    @Published private(set) var typingShortcut: HotKeySpec?
    /// What a row of the 1Password panel shows, left to right.
    @Published var passwordSlots: [PanelSlot] = PanelSlot.order
    func movePasswordSlot(_ slot: PanelSlot, by step: Int) {
        // From the stored order, which the panel's own Move Left / Move Right may have changed since.
        passwordSlots = PanelSlot.moved(slot, by: step, in: PanelSlot.order)
        PanelSlot.order = passwordSlots
    }
    func resetPasswordSlots() {
        passwordSlots = PanelSlot.defaultOrder
        PanelSlot.order = passwordSlots
    }
    /// Enter after a 1Password password: never, when the login was picked with Return, or always.
    @Published var passwordEnter: PasswordEnter = PasswordEnter.current {
        didSet { PasswordEnter.current = passwordEnter }
    }
    /// The tech's own shortcut for typing a 1Password password into a session (nil = the standard ⌃Space).
    @Published private(set) var passwordShortcut: HotKeySpec?
    /// Why screenshots are not being seen, when they are not (shown in the window).
    @Published private(set) var screenshotNote: String?
    /// Canonical incident label ("#INC - 12,345"), or "" when none is set.
    @Published private(set) var incident: String
    /// The last three incident labels used, newest first.
    @Published private(set) var recentIncidents: [String]
    /// The hour (local time) the current incident is forgotten each day, so the next day starts without one.
    nonisolated static let incidentResetHour = 19
    private var incidentTimer: Timer?
    @Published private(set) var docsRoot: URL

    @Published private(set) var accessibilityGranted = Permissions.accessibilityTrusted
    @Published private(set) var launchAtLogin = LoginItem.status == .enabled
    @Published private(set) var loginItemNote: String?
    /// A screenshot is waiting for the pointer to reach ChatGPT.
    @Published var armed = false
    /// Clipboard text is being typed into a remote session right now.
    @Published var typing = false
    /// Which page the window shows.
    @Published var page: MainPage = .switches
    /// The Multi Ping page's own state.
    private(set) lazy var multiPing = MultiPingState(app: self)

    var showWindow: (() -> Void)?
    var showSetup: (() -> Void)?
    /// Opens the step-by-step 1Password setup.
    var showOnePasswordSetup: (() -> Void)?

    private lazy var screenshot = ScreenshotPasteController(state: self)
    private lazy var typer = RemoteTypingController(state: self)
    private lazy var capture = WindowCaptureController(state: self)
    private lazy var sessionKeys: SessionShortcutsController = {
        let keys = SessionShortcutsController()
        keys.onNote = { [weak self] note in self?.sessionShortcutsNote = note }
        keys.onTypeClipboard = { [weak self] in self?.typer.typeFromCommandV() }
        keys.localShortcuts = { [weak self] in self?.localShortcuts() ?? [] }
        return keys
    }()
    /// Text, a login or a Multi Ping is going into a session right now: bringing a chat app forward would cut it off
    /// halfway.
    var workingInSession: Bool { typer.isWorking || multiPing.busy }
    private var workspaceObservers: [NSObjectProtocol] = []
    private var reloading = false
    private var permissionTimer: Timer?

    init() {
        mode = Self.storedMode()
        staleDoubleClick = SpeedyShared.bool(SpeedyShared.staleDoubleClickKey, default: true)
        staleAfterSeconds = min(max(SpeedyShared.defaults.object(forKey: SpeedyShared.staleAfterKey) as? Int ?? 30, 1), 1800)
        captureWindow = SpeedyShared.bool(SpeedyShared.captureWindowKey, default: true)
        // Off until the tech asks for it: it changes what ⌘Space and ⌘Tab do while a session is in front.
        sessionShortcuts = SpeedyShared.bool(SpeedyShared.sessionShortcutsKey, default: false)
        // Neither ticked cannot be chosen in the window; stored that way, it is read as both.
        let spotlight = SpeedyShared.bool(SpeedyShared.sessionSpotlightKey, default: true)
        let appSwitcher = SpeedyShared.bool(SpeedyShared.sessionAppSwitcherKey, default: true)
        let windowsKeys = SpeedyShared.bool(SpeedyShared.sessionWindowsKeysKey, default: true)
        // None ticked cannot be chosen in the window; stored that way, it is read as all of them.
        let none = !spotlight && !appSwitcher && !windowsKeys
        sessionSpotlight = spotlight || none
        sessionAppSwitcher = appSwitcher || none
        sessionWindowsKeys = windowsKeys || none
        // Off unless chosen; someone who had ⌘V ticked under the Mac shortcuts (with those on) keeps it.
        if let stored = SpeedyShared.defaults.object(forKey: SpeedyShared.computerPasteKey) as? Bool {
            computerPaste = stored
        } else {
            // First run after 0.8.0, where ⌘V was a fourth tick under the Mac shortcuts: carry it over and store it
            // (init does not run didSet), so it no longer follows the Mac shortcuts switch.
            let hadCommandV = SpeedyShared.bool(SpeedyShared.sessionCommandVKey, default: true)
            let hadShortcuts = SpeedyShared.bool(SpeedyShared.sessionShortcutsKey, default: false)
            computerPaste = hadShortcuts && hadCommandV
            SpeedyShared.defaults.set(hadShortcuts && hadCommandV, forKey: SpeedyShared.computerPasteKey)
            // ⌘V was all that was ticked: the Mac shortcuts had nothing else to do, so they stay off rather than
            // turning ⌘Space, ⌘Tab and the Windows keys on.
            if none, hadShortcuts, hadCommandV {
                sessionShortcuts = false
                SpeedyShared.defaults.set(false, forKey: SpeedyShared.sessionShortcutsKey)
            }
        }
        if none {   // store what is read, so the next switch-on starts from all three
            for key in [SpeedyShared.sessionSpotlightKey, SpeedyShared.sessionAppSwitcherKey, SpeedyShared.sessionWindowsKeysKey] {
                SpeedyShared.defaults.set(true, forKey: key)
            }
        }
        captureShortcut = HotKeySpec.load(.capture).flatMap { $0.leavesBareModifierTapOnRemote ? nil : $0 }
        autoUpdate = SpeedyShared.bool(SpeedyShared.autoUpdateKey, default: true)
        // Someone running a build Apple has not notarized is a beta tester; a notarized install stays on full releases.
        betaUpdates = SpeedyShared.bool(SpeedyShared.betaUpdatesKey, default: !Updater.runningCopyIsNotarized)
        screenshotPaste = SpeedyShared.bool(SpeedyShared.screenshotPasteKey, default: true)
        remoteTyping = SpeedyShared.bool(SpeedyShared.remoteTypingKey, default: true)
        // The Safe pace is gone from the window (2026-10-26); everyone types at the Fast pace.
        fastTyping = true
        saveScreenshots = SpeedyShared.bool(SpeedyShared.saveScreenshotsKey, default: false)
        keepNormalScreenshots = SpeedyShared.bool(SpeedyShared.keepNormalScreenshotsKey, default: true)
        pasteTrigger = SpeedyShared.defaults.string(forKey: SpeedyShared.pasteTriggerKey).flatMap(PasteTrigger.init(rawValue:)) ?? .hover
        pasteShortcut = HotKeySpec.load(.paste)
        autoSendFromSession = SpeedyShared.bool(SpeedyShared.autoSendFromSessionKey, default: false)
        multiCapture = SpeedyShared.bool(SpeedyShared.multiCaptureKey, default: false)
        autoMCP = SpeedyShared.bool(SpeedyShared.autoMCPKey, default: false)
        let storedTargets = (SpeedyShared.defaults.stringArray(forKey: SpeedyShared.pasteTargetsKey) ?? []).compactMap(PasteTarget.init(rawValue:))
        pasteTargets = storedTargets.isEmpty ? [.chatGPT] : Set(storedTargets)
        let storedChats = (SpeedyShared.defaults.stringArray(forKey: SpeedyShared.chatPriorityKey) ?? []).compactMap(PasteTarget.init(rawValue:))
        chatPriority = storedChats + PasteTarget.allCases.filter { !storedChats.contains($0) }
        let storedPlaces = (SpeedyShared.defaults.stringArray(forKey: SpeedyShared.browserPriorityKey) ?? []).filter(PasteTarget.defaultPlaces.contains)
        placePriority = storedPlaces + PasteTarget.defaultPlaces.filter { !storedPlaces.contains($0) }
        typingShortcut = HotKeySpec.load(.typing).flatMap { $0.leavesBareModifierTapOnRemote ? nil : $0 }
        passwordShortcut = HotKeySpec.load(.password).flatMap { $0.leavesBareModifierTapOnRemote ? nil : $0 }
        let storedIncident = SpeedyShared.defaults.string(forKey: SpeedyShared.incidentKey) ?? ""
        incident = storedIncident
        let storedRecents = Array((SpeedyShared.defaults.stringArray(forKey: SpeedyShared.recentIncidentsKey) ?? []).prefix(3))
        // One set before Speedy Bot kept recent ones is the first of them.
        recentIncidents = storedRecents.isEmpty && !storedIncident.isEmpty ? [storedIncident] : storedRecents
        docsRoot = SpeedyShared.defaults.string(forKey: SpeedyShared.docsFolderKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? Documentation.defaultRoot
    }

    /// The stored mode, reconciled with the plain on/off switch the Control Center control flips.
    private static func storedMode() -> MasterMode {
        let enabled = SpeedyShared.bool(SpeedyShared.enabledKey, default: true)
        let stored = SpeedyShared.defaults.string(forKey: SpeedyShared.modeKey).flatMap(MasterMode.init(rawValue:))
        if !enabled { return .off }
        if let stored, stored != .off { return stored }
        // A fresh install starts in Auto: it only does anything while a ScreenConnect session is open, so it
        // leaves the Mac alone the rest of the time until the tech decides otherwise.
        if stored == nil { return .auto }
        // Switched back on (the Control Center control) after being Off: whichever of On and Auto it was using.
        let last = SpeedyShared.defaults.string(forKey: SpeedyShared.lastOnModeKey).flatMap(MasterMode.init(rawValue:))
        return last == nil || last == .off ? .on : last!
    }

    private func senseScreenConnect() {
        let open = NSWorkspace.shared.runningApplications.contains(where: FrontmostAppGate.isScreenConnect)
        guard open != screenConnectOpen else { return }
        if !open { sessionClosedAt = Date() }
        screenConnectOpen = open
        publishState()
        SpeedyShared.log.notice("ScreenConnect session is \(open ? "open" : "closed", privacy: .public)")
        apply()
    }

    func start() {
        screenConnectOpen = NSWorkspace.shared.runningApplications.contains(where: FrontmostAppGate.isScreenConnect)
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.senseScreenConnect() }
            })
        }
        SpeedyShared.defaults.set(true, forKey: SpeedyShared.appRunningKey)
        // Remember the mode it starts in (setting `mode` in init does not run its didSet), so switching off and
        // on again from outside comes back to it.
        if mode != .off { SpeedyShared.defaults.set(mode.rawValue, forKey: SpeedyShared.lastOnModeKey) }
        reloadControl()
        publishState()
        screenshot.onScreenshot = { [weak self] ref in self?.saveScreenshotIfWanted(ref) }
        apply()
        screenshot.adoptLeftoverWake()
        // The Accessibility switch lives in System Settings; notice when the tech flips it.
        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPermission() }
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        permissionTimer = t
        updater.start()
        // The incident number is forgotten every evening at 7 pm (also when the Mac was asleep or Speedy Bot was not
        // running then): checked now and once a minute.
        forgetIncidentIfStale()
        let it = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.forgetIncidentIfStale() }
        }
        it.tolerance = 10
        RunLoop.main.add(it, forMode: .common)
        incidentTimer = it
    }

    /// Put the Mac back the way it was: the screenshot settings return to the tech's own values.
    func shutdown() {
        screenshot.stop()
        ChatSend.releaseAccessibility(wait: true)   // ChatGPT's flag goes off before the app exits
        typer.setEnabled(false)
        typer.setPasswordEnabled(false)
        capture.setEnabled(false)
        sessionKeys.setShortcuts([])
        ScreencapturePrefs.restore()
        SpeedyShared.defaults.set(false, forKey: SpeedyShared.appRunningKey)
        reloadControl()
        publishState(running: false)
    }

    private func reloadControl() {
        if #available(macOS 26.0, *) { ControlCenter.shared.reloadControls(ofKind: SpeedyShared.controlKind) }
    }

    /// The Control Center control (or another copy of the app) changed the stored switches.
    func reloadFromStore() {
        reloading = true
        // The stored mode is left alone here: when the Control Center control switches Speedy Bot off and on
        // again, it comes back as whatever it was (On or Auto), not always On.
        mode = Self.storedMode()
        screenshotPaste = SpeedyShared.bool(SpeedyShared.screenshotPasteKey, default: true)
        remoteTyping = SpeedyShared.bool(SpeedyShared.remoteTypingKey, default: true)
        fastTyping = true
        saveScreenshots = SpeedyShared.bool(SpeedyShared.saveScreenshotsKey, default: false)
        keepNormalScreenshots = SpeedyShared.bool(SpeedyShared.keepNormalScreenshotsKey, default: true)
        pasteTrigger = SpeedyShared.defaults.string(forKey: SpeedyShared.pasteTriggerKey).flatMap(PasteTrigger.init(rawValue:)) ?? .hover
        reloading = false
        apply()
        publishState()
    }

    // MARK: control from outside (a Logitech keypad key, Shortcuts, a script)

    /// The mode Speedy Bot goes back to when it is switched on again (On or Auto; Auto the first time).
    var lastOnMode: MasterMode {
        let stored = SpeedyShared.defaults.string(forKey: SpeedyShared.lastOnModeKey).flatMap(MasterMode.init(rawValue:))
        return stored == nil || stored == .off ? .auto : stored!
    }

    /// Off, or back to whichever of On and Auto it was in before.
    func toggle() { mode = mode == .off ? lastOnMode : .off }

    /// Carries out a speedybot:// link. False when it is not one, or names no known action.
    @discardableResult
    func handle(url: URL) -> Bool {
        guard let action = SpeedyLink.action(of: url) else {
            SpeedyShared.log.notice("ignored link: \(url.absoluteString, privacy: .public)")
            return false
        }
        SpeedyShared.log.notice("link: \(action.rawValue, privacy: .public)")
        switch action {
        case .toggle: toggle(); announceMode()
        case .on: mode = .on; announceMode()
        case .auto: mode = .auto; announceMode()
        case .off: mode = .off; announceMode()
        case .enable: if mode == .off { mode = lastOnMode }; announceMode()
        case .start: publishState()
        case .show: page = .switches; showWindow?()
        case .multiPing: page = .multiPing; showWindow?()
        case .setUpOnePassword: showOnePasswordSetup?()
        }
        return true
    }

    /// The keypad's action keys (Logitech plugin, via local Darwin notifications).
    enum KeyAction: String { case type, capture, paste, pasteSend, autoSend, autoMCP, ticket, ticket1, ticket2, ticket3, ticketNew, password }

    func keyAction(_ action: KeyAction) {
        SpeedyShared.log.notice("keypad: \(action.rawValue, privacy: .public)")
        // The setting keys work whatever the mode.
        switch action {
        case .autoSend:
            autoSendFromSession.toggle()
            Toast.show(autoSendFromSession ? "Auto-send is on" : "Auto-send is off", seconds: 1.6)
            return
        case .autoMCP:
            autoMCP.toggle()
            Toast.show(autoMCP ? "Auto LLM on: screenshots go to whichever of \(pasteTargetNames) the pointer was last over"
                               : "Auto LLM off: screenshots go to \(pasteTargetNames)", seconds: 2.2)
            return
        case .ticket:
            // After this notification has been handled: the popup runs its own loop until it is answered.
            DispatchQueue.main.async { MainActor.assumeIsolated { self.askForIncident() } }
            return
        case .ticketNew:
            DispatchQueue.main.async { MainActor.assumeIsolated { self.askForIncident(fresh: true) } }
            return
        case .ticket1, .ticket2, .ticket3:
            useRecentIncident(action == .ticket1 ? 0 : action == .ticket2 ? 1 : 2)
            return
        default:
            break
        }
        let pasteKey = action == .paste || action == .pasteSend
        // The Password key also types on .fm sites on this Mac, so it works in Auto with no session open.
        let passwordKey = action == .password && masterEnabled
        // In Auto, just after a session closes, its last screenshot can still be pasted from the keypad.
        guard active || passwordKey || (pasteKey && lingering && screenshot.hasShotFromSession(closedAt: sessionClosedAt)) else {
            Toast.show(mode == .off ? "Speedy Bot is off" : "Speedy Bot: Auto, waiting for a ScreenConnect session", seconds: 2)
            return
        }
        switch action {
        case .type:
            screenshot.cancelKeyIntent("another key")
            typer.typeFromKey()
        case .password:
            screenshot.cancelKeyIntent("another key")
            typer.passwordFromKey()
        case .capture:
            screenshot.cancelKeyIntent("another key")
            capture.captureFromKey()
        case .autoSend, .autoMCP, .ticket, .ticket1, .ticket2, .ticket3, .ticketNew:
            break
        case .paste, .pasteSend:
            screenshot.pasteFromKey(send: action == .pasteSend, canCapture: active && screenConnectOpen,
                                    captureInFlight: capture.capturing) { [weak self] in
                self?.capture.captureFromKey() ?? false
            }
        }
    }

    /// A short note on screen, since a key press on a keypad gives no other sign.
    private func announceMode() {
        switch mode {
        case .off: Toast.show("Speedy Bot is off", seconds: 1.4)
        case .on: Toast.show("Speedy Bot is on", seconds: 1.4)
        case .auto: Toast.show(screenConnectOpen ? "Speedy Bot is on (Auto)" : "Speedy Bot: Auto, waiting for a ScreenConnect session", seconds: 1.8)
        }
    }

    /// Where Speedy Bot writes what it is doing, for other tools to show (the Logitech keypad key).
    nonisolated static var stateFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Speedy Bot", isDirectory: true)
            .appendingPathComponent("state.json")
    }

    /// Writes the state file. Small and written whole, so a reader never sees half of it.
    func publishState(running: Bool = true) {
        let info: [String: Any] = [
            "mode": mode.rawValue,
            "active": running && active,
            "sessionOpen": screenConnectOpen,
            "running": running,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "version": Updater.currentVersion,
            "updatedAt": Int(Date().timeIntervalSince1970),
            // For the keypad's setting keys: auto-send, Auto LLM, and the ticket number.
            "autoSend": autoSendFromSession,
            "autoMCP": autoMCP,
            "incident": incident,
            "recentIncidents": recentIncidents,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]) else { return }
        let url = Self.stateFileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func changed(_ key: String, _ value: Bool) {
        guard !reloading else { return }
        SpeedyShared.defaults.set(value, forKey: key)
        apply()
        publishState()
        if key == SpeedyShared.saveScreenshotsKey, value, incident.isEmpty {
            // Ask which incident the screenshots belong to, once the switch has finished flipping.
            DispatchQueue.main.async { MainActor.assumeIsolated { self.askForIncident() } }
        }
    }

    /// One of the ticks under "Mac shortcuts in ScreenConnect sessions" changed. With none left there is nothing to
    /// do: the switch goes off, and every tick comes back for the next time it is switched on.
    private func sessionShortcutTicked(_ key: String, _ value: Bool) {
        guard !reloading else { return }
        if !sessionSpotlight, !sessionAppSwitcher, !sessionWindowsKeys {
            sessionShortcuts = false
            sessionSpotlight = true
            sessionAppSwitcher = true
            sessionWindowsKeys = true
            return
        }
        // ⌘Space and ⌘Tab: neither left is fine now that the others remain.
        changed(key, value)
    }

    /// This Mac's own shortcuts, kept from a Windows hold: Speedy Bot's typing, capture, paste and password keys,
    /// macOS's screenshot keys (⇧⌘3, 4, 5, 6) and Lock Screen (⌃⌘Q).
    func localShortcuts() -> Set<KeyEventTap.LocalShortcut> {
        func flags(_ carbon: Int) -> UInt64 {
            var f: UInt64 = 0
            if carbon & cmdKey != 0 { f |= SessionKeyRouter.command }
            if carbon & shiftKey != 0 { f |= SessionKeyRouter.shift }
            if carbon & optionKey != 0 { f |= SessionKeyRouter.option }
            if carbon & controlKey != 0 { f |= SessionKeyRouter.control }
            return f
        }
        var specs = [typingShortcut ?? HotKeySpec(keyCode: Int(LayoutKeyMap.keyCodeWithCommand(for: "v") ?? CGKeyCode(kVK_ANSI_V)), carbonModifiers: cmdKey | shiftKey),
                     captureShortcut ?? WindowCaptureController.defaultShortcut,
                     passwordShortcut ?? HotKeySpec.defaultPassword]
        if let pasteShortcut { specs.append(pasteShortcut) }
        var set = Set(specs.map { KeyEventTap.LocalShortcut(keyCode: UInt16($0.keyCode), modifiers: flags($0.carbonModifiers)) })
        for key in SessionKeyRouter.screenshotKeys {
            set.insert(KeyEventTap.LocalShortcut(keyCode: key, modifiers: SessionKeyRouter.command | SessionKeyRouter.shift))
        }
        let q = UInt16(LayoutKeyMap.keyCodeWithCommand(for: "q") ?? CGKeyCode(kVK_ANSI_Q))
        set.insert(KeyEventTap.LocalShortcut(keyCode: q, modifiers: SessionKeyRouter.command | SessionKeyRouter.control))
        return set
    }

    // MARK: what each session's machine runs (Windows holds)

    /// The machine of the session window nearest the front, for the menu bar's "is Windows / is a Mac" choice.
    func frontSessionMachine() -> String? {
        SessionWindows.all().lazy.compactMap { PickMemory.machine(fromTitle: $0.title) }.first
    }

    /// What a machine runs, when known (read off its screen or set by the tech).
    func sessionOS(of machine: String) -> RemoteOS? { SessionOSBook.shared.entry(machine: machine)?.os }

    func setSessionOS(_ os: RemoteOS, machine: String) {
        SessionOSBook.shared.set(os, machine: machine, byTech: true)
        Toast.show("\(machine) is \(os == .windows ? "Windows" : "a Mac"): \(os == .windows ? "⌘C is Ctrl+C there, ⌘Tab is Alt+Tab" : "⌘ shortcuts go there as they are")", seconds: 2.5)
    }

    private func apply() {
        screenshot.trigger = pasteTrigger
        screenshot.targets = pasteTargets
        screenshot.chatPriority = chatPriority
        screenshot.placePriority = placePriority
        screenshot.autoMCP = autoMCP
        screenshot.autoSendFromSession = autoSendFromSession
        screenshot.multiCapture = multiCapture
        screenshot.shortcut = pasteShortcut
        screenshot.pasteEnabled = screenshotPaste
        if !masterEnabled { screenshot.cancelPendingSends() }   // Off means nothing waiting goes out either
        // Resting the pointer pastes a fresh screenshot; an old one then needs a double-click (if the tech wants that).
        screenshot.hoverMaxAge = staleDoubleClick ? TimeInterval(min(max(staleAfterSeconds, 1), 1800)) : nil
        screenshotNote = nil
        if !((active || lingering) && (screenshotPaste || saveScreenshots)) {
            screenshot.stop()
            ScreencapturePrefs.restore()
        } else if keepNormalScreenshots {
            // The tech's own screenshot settings stay exactly as they are; the saved file is picked up instead.
            ScreencapturePrefs.restore()
            if ScreencapturePrefs.sendsToClipboard {
                screenshot.start(source: .clipboard)
            } else {
                let folder = ScreencapturePrefs.screenshotFolder
                if !screenshot.start(source: .folder(folder)) {
                    screenshotNote = "Speedy Bot cannot see your screenshot folder (\(folder.lastPathComponent)). Allow it under System Settings > Privacy & Security > Files & Folders, then switch this off and on."
                    SpeedyShared.log.error("cannot watch the screenshot folder")
                }
            }
        } else {
            // Screenshots go straight to the clipboard, so the paste is instant.
            ScreencapturePrefs.applyClipboardMode()
            screenshot.start(source: .clipboard)
        }
        typer.setEnabled(active && remoteTyping)
        typer.setPasswordEnabled(masterEnabled && remoteTyping)
        capture.setEnabled(active && captureWindow && screenConnectOpen)
        var keys: [SystemShortcut] = []
        if active && sessionShortcuts {
            if sessionSpotlight { keys.append(.spotlight) }
            if sessionAppSwitcher { keys.append(.appSwitcher) }
        }
        // ⌘V types with the typing engine, so only while typing into sessions is on.
        // In a Windows hold, ⌘V types (Computer paste) or is Ctrl+V; the typing engine does the typing either way.
        sessionKeys.setShortcuts(keys, commandV: active && sessionShortcuts && computerPaste && remoteTyping,
                                 windowsKeys: active && sessionShortcuts && sessionWindowsKeys)
        typer.setComputerPaste(computerPaste && remoteTyping)
    }

    /// The 1Password search opened or closed. While it is up it has the keyboard, so ⌘Space and ⌘Tab are not handed
    /// to the session behind it.
    func passwordSearchChanged(open: Bool) {
        sessionKeys.setPaused(open)
        typer.setSearchOpen(open)
        if !open { passwordSlots = PanelSlot.order }   // buttons may have been moved in the panel
    }

    /// The capture shortcut was used: the screenshot that follows was taken from the session.
    func noteSessionCapture() { screenshot.noteSessionCapture() }
    /// The capture of the session window did not produce a picture: a keypad paste waiting for it is dropped.
    func sessionCaptureFailed() { screenshot.noteSessionCaptureFailed() }

    /// Where screenshots are being looked for right now (nil when neither screenshot feature is running).
    var screenshotSource: ScreenshotSource? { screenshot.source }

    // MARK: shortcuts

    var captureShortcutLabel: String { (captureShortcut ?? WindowCaptureController.defaultShortcut).label }

    /// Two jobs on one key combination cannot both work. Says which job already has it, if any.
    func owner(of spec: HotKeySpec, except slot: HotKeySpec.Slot) -> String? {
        let typing = typingShortcut ?? HotKeySpec(keyCode: Int(LayoutKeyMap.keyCodeWithCommand(for: "v") ?? CGKeyCode(kVK_ANSI_V)), carbonModifiers: cmdKey | shiftKey)
        let capture = captureShortcut ?? WindowCaptureController.defaultShortcut
        if slot != .typing, spec == typing { return "typing into ScreenConnect" }
        if slot != .capture, spec == capture { return "capturing the ScreenConnect window" }
        if slot != .paste, let pasteShortcut, spec == pasteShortcut { return "pasting a screenshot into \(pasteTargetNames)" }
        if slot != .password, spec == (passwordShortcut ?? HotKeySpec.defaultPassword) { return "typing a 1Password password" }
        // Over a session these never get as far as a shortcut of Speedy Bot's own: they go to the remote machine.
        if sessionShortcuts {
            if sessionSpotlight, spec == HotKeySpec(keyCode: kVK_Space, carbonModifiers: cmdKey) { return "Spotlight on the remote machine" }
            if sessionAppSwitcher, spec.keyCode == kVK_Tab, spec.carbonModifiers == cmdKey || spec.carbonModifiers == cmdKey | shiftKey {
                return "the app switcher on the remote machine"
            }
        }
        return nil
    }

    private func refuse(_ spec: HotKeySpec?, for slot: HotKeySpec.Slot) -> Bool {
        guard let spec else { return false }
        if let job = owner(of: spec, except: slot) {
            NSSound.beep()
            Toast.show("\(spec.label) is already the shortcut for \(job)", seconds: 3)
            return true
        }
        // The typing and capture shortcuts are pressed inside a session, where the remote sees the modifiers.
        if slot != .paste, spec.leavesBareModifierTapOnRemote {
            NSSound.beep()
            Toast.show("Add ⇧ or ⌃ to that shortcut. On its own, ⌘ reaches the remote as the Windows key and ⌥ as Alt, and the Start menu or a menu would open", seconds: 6)
            return true
        }
        return false
    }

    func setCaptureShortcut(_ spec: HotKeySpec?) {
        if refuse(spec, for: .capture) { return }
        captureShortcut = spec
        HotKeySpec.save(spec, .capture)
        apply()
    }

    var typingShortcutLabel: String { typingShortcut?.label ?? HotKeySpec.defaultLabel }

    func setTypingShortcut(_ spec: HotKeySpec?) {
        if refuse(spec, for: .typing) { return }
        typingShortcut = spec
        HotKeySpec.save(spec, .typing)
        typer.shortcutChanged()
    }

    var passwordShortcutLabel: String { passwordShortcut?.label ?? HotKeySpec.defaultPasswordLabel }

    func setPasswordShortcut(_ spec: HotKeySpec?) {
        if refuse(spec, for: .password) { return }
        passwordShortcut = spec
        HotKeySpec.save(spec, .password)
        typer.shortcutChanged()
    }

    func setPasteShortcut(_ spec: HotKeySpec?) {
        if refuse(spec, for: .paste) { return }
        pasteShortcut = spec
        HotKeySpec.save(spec, .paste)
        apply()
    }

    // MARK: documentation

    /// What is in the incident field right now, before Return or a click elsewhere commits it.
    var incidentDraft: String?

    func setIncident(_ raw: String) {
        incidentDraft = nil
        let value = Incident.canonical(raw)
        if !value.isEmpty {
            // Set (or picked again) today: kept until the next 7 pm, and first among the recent ones.
            SpeedyShared.defaults.set(Date().timeIntervalSince1970, forKey: SpeedyShared.incidentSetAtKey)
            let recents = Array(([value] + recentIncidents.filter { $0 != value }).prefix(3))
            if recents != recentIncidents {
                recentIncidents = recents
                SpeedyShared.defaults.set(recents, forKey: SpeedyShared.recentIncidentsKey)
                if value == incident { publishState() }
            }
        }
        guard value != incident else { return }
        incident = value
        SpeedyShared.defaults.set(value, forKey: SpeedyShared.incidentKey)
        publishState()
    }

    func askForIncident(fresh: Bool = false) {
        if let answer = IncidentPrompt.ask(current: fresh ? "" : incident) { setIncident(answer) }
    }

    /// The most recent 7 pm at or before `now`.
    nonisolated static func lastIncidentReset(before now: Date = Date(), calendar: Calendar = .current) -> Date {
        let today = calendar.date(bySettingHour: incidentResetHour, minute: 0, second: 0, of: now) ?? now
        return today <= now ? today : (calendar.date(byAdding: .day, value: -1, to: today) ?? today)
    }

    /// Forgets the incident number once 7 pm has passed since it was set (it stays among the recent ones).
    func forgetIncidentIfStale(now: Date = Date()) {
        guard !incident.isEmpty else { return }
        let setAt = SpeedyShared.defaults.double(forKey: SpeedyShared.incidentSetAtKey)
        guard setAt > 0 else {
            // Set before Speedy Bot kept the time: counts from now.
            SpeedyShared.defaults.set(now.timeIntervalSince1970, forKey: SpeedyShared.incidentSetAtKey)
            return
        }
        guard Date(timeIntervalSince1970: setAt) < Self.lastIncidentReset(before: now) else { return }
        SpeedyShared.log.notice("incident: forgotten at the evening reset")
        if !recentIncidents.contains(incident) {
            recentIncidents = Array(([incident] + recentIncidents).prefix(3))
            SpeedyShared.defaults.set(recentIncidents, forKey: SpeedyShared.recentIncidentsKey)
        }
        incident = ""
        SpeedyShared.defaults.set("", forKey: SpeedyShared.incidentKey)
        publishState()
    }

    /// The keypad's ticket page: use recent incident `index` (0 = newest).
    private func useRecentIncident(_ index: Int) {
        guard index < recentIncidents.count else {
            Toast.show("No recent ticket there yet. Press New to enter one", seconds: 2)
            return
        }
        setIncident(recentIncidents[index])
        Toast.show("Ticket: \(incident)", seconds: 1.6)
    }

    func setDocsRoot(_ url: URL) {
        docsRoot = url
        SpeedyShared.defaults.set(url.path, forKey: SpeedyShared.docsFolderKey)
    }

    func chooseDocsRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        panel.message = "Choose where Speedy Bot keeps saved screenshots."
        panel.directoryURL = docsRoot.deletingLastPathComponent()
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { setDocsRoot(url) }
    }

    /// Opens the current incident's folder (or the top folder when it has no screenshots yet).
    func openDocsFolder() {
        let fm = FileManager.default
        let incidentFolder = Documentation.folder(root: docsRoot, incident: incident)
        if fm.fileExists(atPath: incidentFolder.path) { NSWorkspace.shared.open(incidentFolder); return }
        try? fm.createDirectory(at: docsRoot, withIntermediateDirectories: true)
        NSWorkspace.shared.open(docsRoot)
    }

    private func saveScreenshotIfWanted(_ ref: ScreenshotRef) {
        guard active || lingering, saveScreenshots else { return }
        if let draft = incidentDraft { setIncident(draft) }   // a number typed but not yet confirmed still counts
        let shot: (data: Data, ext: String)
        switch ref {
        case .clipboard:
            guard let onClipboard = Documentation.screenshotOnClipboard() else {
                SpeedyShared.log.notice("screenshot could not be read from the clipboard for saving")
                Toast.show("Could not read the screenshot to save it. Allow Speedy Bot under Privacy & Security > Paste from Other Apps", seconds: 5)
                return
            }
            shot = onClipboard
        case .file(let url):
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                SpeedyShared.log.notice("screenshot file could not be read for saving")
                return
            }
            shot = (data, url.pathExtension.isEmpty ? "png" : url.pathExtension.lowercased())
        }
        let root = docsRoot, incident = self.incident
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try Documentation.save(shot.data, ext: shot.ext, root: root, incident: incident) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch result {
                    case .success(let url):
                        _ = url
                        SpeedyShared.log.notice("screenshot saved for documentation")
                        Toast.show("Saved to " + (incident.isEmpty ? Incident.unfiledFolder : incident), seconds: 1.4)
                    case .failure(let error):
                        SpeedyShared.log.error("screenshot save failed: \(error.localizedDescription, privacy: .private)")
                        Toast.show("Could not save the screenshot: \(error.localizedDescription)", seconds: 4)
                    }
                }
            }
        }
    }

    private func refreshPermission() {
        senseScreenConnect()   // in case a launch or quit notification was missed
        // The grace period after a session closed has run out: wind the screenshot side down.
        if !active, !lingering, screenshot.source != nil { apply() }
        if (active || lingering) && (screenshotPaste || saveScreenshots) {
            if keepNormalScreenshots {
                // The tech may change where screenshots are saved, or point them at the clipboard; follow them.
                // A folder that was renamed, deleted or unmounted is looked for again.
                let wanted: ScreenshotSource = ScreencapturePrefs.sendsToClipboard ? .clipboard : .folder(ScreencapturePrefs.screenshotFolder)
                if screenshot.source != wanted || !screenshot.isHealthy { apply() }
            } else {
                ScreencapturePrefs.reassertIfDrifted()
            }
        }
        let now = Permissions.accessibilityTrusted
        if now != accessibilityGranted {
            accessibilityGranted = now
            SpeedyShared.log.notice("accessibility permission is now \(now ? "granted" : "missing", privacy: .public)")
        }
        // The key tap for ⌘Space and ⌘Tab follows the permission, and a missed app switch is caught up with here.
        sessionKeys.sync()
        typer.resyncShortcuts()
    }

    func requestAccessibility() {
        Permissions.requestAccessibilityPrompt()
        NSWorkspace.shared.open(Permissions.accessibilitySettingsURL)
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            try LoginItem.set(enabled: on)
            loginItemNote = nil
        } catch {
            loginItemNote = "Could not change the login item: \(error.localizedDescription)"
        }
        launchAtLogin = LoginItem.status == .enabled
        if on, LoginItem.status == .requiresApproval {
            loginItemNote = "Allow Speedy Bot under System Settings > General > Login Items."
        }
    }
}
