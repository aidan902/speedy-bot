import AppKit
import os

/// Where a screenshot turned up.
enum ScreenshotRef: Equatable {
    /// On the clipboard, at this change count.
    case clipboard(changeCount: Int)
    /// Saved by the system as a file (the tech's normal screenshot behaviour).
    case file(URL)
}

/// Where to look for screenshots.
enum ScreenshotSource: Equatable {
    case clipboard
    case folder(URL)
}

/// The chat apps a screenshot can be pasted into.
enum PasteTarget: String, CaseIterable, Identifiable {
    case chatGPT, claude, grok

    var id: String { rawValue }
    var title: String {
        switch self {
        case .chatGPT: return "ChatGPT"
        case .claude: return "Claude"
        case .grok: return "Grok"
        }
    }

    /// ChatGPT, and any app that declares itself a target (see `declaredTarget`), route a paste made anywhere in the
    /// window to the message box; there their search and rename fields are the places a picture must not go. The
    /// others get a plain Cmd+V wherever the cursor is.
    func refusesOtherTextFields(in app: NSRunningApplication) -> Bool {
        // In a browser the address bar is a text field too, and a picture must not go there.
        self == .chatGPT || Self.declaredTarget(of: app) == self || Self.isBrowser(app)
    }

    /// Browsers a chat app's website can be open in.
    static let browserBundleIDs: Set<String> = ["com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser",
                                                "com.brave.Browser", "com.microsoft.edgemac"]
    static func isBrowser(_ app: NSRunningApplication) -> Bool { browserBundleIDs.contains(app.bundleIdentifier ?? "") }
    /// Where a chat can be open, for the priority order: the chat app's own app ("app"), then the browsers.
    static let appPlace = "app"
    static let defaultPlaces = [appPlace, "com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser",
                                "com.brave.Browser", "com.microsoft.edgemac"]
    static func placeName(_ place: String) -> String {
        switch place {
        case appPlace: return "Grok app"
        case "com.google.Chrome": return "Chrome"
        case "com.apple.Safari": return "Safari"
        case "company.thebrowser.Browser": return "Arc"
        case "com.brave.Browser": return "Brave"
        case "com.microsoft.edgemac": return "Edge"
        default: return place
        }
    }
    /// Chrome and the other Chromium browsers show a page to accessibility only once asked (the switch the ChatGPT
    /// app needs too); Safari always does.
    static func showsPageOnlyWhenAsked(_ app: NSRunningApplication) -> Bool {
        isBrowser(app) && app.bundleIdentifier != "com.apple.Safari"
    }

    /// The chat app's website, which counts as the app when it is open in a browser: grok.com for Grok.
    var website: String? { self == .grok ? "grok.com" : nil }

    /// The chat target a window is: its app's own, or, in a browser, the chat app whose website the window shows. A
    /// browser window counts when its title names the chat app (grok.com's tabs say "Grok") and, where the browser
    /// tells the page's address (Safari always; Chrome only once its accessibility is on), that address is the
    /// website. Asked on every pointer tick, so the address is looked up once per window and title.
    static func matching(_ app: NSRunningApplication, window: WindowUnderPointer, in targets: Set<PasteTarget>) -> PasteTarget? {
        if let target = matching(app, in: targets) { return target }
        guard isBrowser(app) else { return nil }
        for target in allCases where targets.contains(target) {
            guard let site = target.website, window.title.localizedCaseInsensitiveContains(target.title) else { continue }
            let key = "\(window.windowID)|\(window.title)"
            if let known = siteCache.withLock({ $0[key] }) {
                if known { return target }
                continue
            }
            let host = ChatSend.pageURL(pid: app.processIdentifier, windowID: window.windowID)?.host?.lowercased()
            let isSite = host.map { $0 == site || $0.hasSuffix("." + site) } ?? true   // address unknown: the title decides
            siteCache.withLock { cache in
                if cache.count > 100 { cache.removeAll() }
                cache[key] = isSite
            }
            if isSite { return target }
        }
        return nil
    }

    private static let siteCache = OSAllocatedUnfairLock(initialState: [String: Bool]())

    func matches(_ app: NSRunningApplication) -> Bool {
        let bid = app.bundleIdentifier ?? ""
        if Self.declaredTarget(of: app) == self { return true }
        switch self {
        case .chatGPT:
            // The current app and Codex.app share the bundle id com.openai.codex, so the name is checked as well;
            // helper processes ("ChatGPT Computer Use", "ChatGPTHelper") have other bundle ids.
            if bid == "com.openai.chat" { return true }
            return bid == "com.openai.codex" && (app.bundleURL?.deletingPathExtension().lastPathComponent == "ChatGPT" || app.localizedName == "ChatGPT")
        case .claude:
            return bid == "com.anthropic.claudefordesktop"
        case .grok:
            return ["ai.x.grok", "com.x.grok", "com.xai.grok"].contains(bid) || (bid.lowercased().contains("grok") && app.localizedName == "Grok")
        }
    }

    /// A chat app can opt in by putting `SBChatTarget` (`chatGPT`, `claude` or `grok`) in its Info.plist: it then
    /// counts as that target. Such an app promises that Cmd+V with a picture anywhere in its window attaches the
    /// picture to its message box. Read once per running app (this is asked on every pointer tick).
    static func declaredTarget(of app: NSRunningApplication) -> PasteTarget? {
        let pid = app.processIdentifier
        let launch = app.launchDate
        if let known = declaredCache.withLock({ $0[pid] }), known.launch == launch { return known.target }
        let raw = app.bundleURL.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "SBChatTarget") as? String }
        let target = raw.flatMap { PasteTarget(rawValue: $0) }
        declaredCache.withLock { cache in
            if cache.count > 200 { cache.removeAll() }
            cache[pid] = (launch, target)
        }
        return target
    }

    private static let declaredCache = OSAllocatedUnfairLock(initialState: [pid_t: (launch: Date?, target: PasteTarget?)]())

    /// Built on Chromium (ChatGPT, Claude): the app shows accessibility only its window frame until an assistive
    /// app asks for the rest (ChatSend.wakeAccessibility), so auto-send can read its message box only after that.
    var needsAccessibilityWake: Bool { self == .chatGPT || self == .claude }

    static func matching(_ app: NSRunningApplication, in targets: Set<PasteTarget>) -> PasteTarget? {
        targets.first { $0.matches(app) }
    }

    /// "ChatGPT", "ChatGPT or Claude", "ChatGPT, Claude or Grok".
    static func names(_ targets: Set<PasteTarget>) -> String {
        let list = allCases.filter(targets.contains).map(\.title)
        guard list.count > 1 else { return list.first ?? "ChatGPT" }
        return list.dropLast().joined(separator: ", ") + " or " + list.last!
    }
}

/// What makes a waiting screenshot go into ChatGPT.
enum PasteTrigger: String, CaseIterable, Identifiable {
    /// The pointer moves onto the ChatGPT window. No click, no key, no waiting.
    case hover
    /// A double-click, or a triple-click, anywhere in the ChatGPT window.
    case doubleClick, tripleClick
    /// A keyboard shortcut the tech chose (also what a mouse button mapped to a keystroke sends).
    case shortcut

    var id: String { rawValue }
    var title: String {
        switch self {
        case .hover: return "Pointer moves onto LLM(s)"
        case .doubleClick: return "Double-click in LLM(s)"
        case .tripleClick: return "Triple-click in LLM(s)"
        case .shortcut: return "Keyboard shortcut"
        }
    }
}

/// Feature A: a fresh screenshot is pasted into ChatGPT, once per screenshot, when the tech's chosen trigger
/// happens: the pointer coming back onto the ChatGPT window (the default), a double- or triple-click in it,
/// or a keyboard shortcut.
///
///   a screenshot arrives (on the clipboard, or as a saved file) -> ARMED
///   the trigger happens -> bring ChatGPT forward, Cmd+V
///   anything else copied, or three minutes pass -> disarmed, nothing is pasted
///
/// The same watchers also feed "save screenshots for documentation" through `onScreenshot`.
@MainActor
final class ScreenshotPasteController {
    private struct Armed { let id: Int; let ref: ScreenshotRef; let at: Date }
    /// A paste the tech asks for in the chat app itself: moving onto it, a double- or triple-click (when), the shortcut.
    private enum ChatAsk { case hover, click(at: Date), shortcut, lastChat }

    private unowned let state: AppState
    private lazy var clipboardWatcher = PasteboardWatcher { [weak self] count, isScreenshot in
        self?.clipboardChanged(count, isScreenshot: isScreenshot)
    }
    private lazy var folderWatcher = ScreenshotFolderWatcher { [weak self] url in self?.fileArrived(url) }
    private var pointerTimer: Timer?
    private var hoverTimer: Timer?
    private var armed: Armed?
    private var nextID = 1
    private var sawPointerElsewhere = false
    private var lastSeenOffChatGPT = Date.distantPast
    private var dwellTicks = 0
    private var loggedOccluder = false
    private var pasting = false
    private(set) var source: ScreenshotSource?
    /// Pasting itself. The watchers also run for saving screenshots, so this can be off while running.
    var pasteEnabled = true {
        didSet {
            if !pasteEnabled {
                disarm("paste switched off")
                keyIntent = nil
                pendingSends.removeAll()   // nothing waiting to send may still go
                releaseIfIdle()
            }
            syncTriggers()
        }
    }
    var trigger = PasteTrigger.hover { didSet { syncTriggers() } }
    /// Which chat apps count. Always at least one.
    var targets: Set<PasteTarget> = [.chatGPT] { didSet { if targets != oldValue { releaseIfIdle(); primeChatApps() } } }
    /// Which chat app is chosen first, and where (Grok's own app or a browser), when several are open and none was
    /// just used.
    var chatPriority: [PasteTarget] = PasteTarget.allCases
    var placePriority: [String] = PasteTarget.defaultPlaces
    /// Auto LLM: the chat window the pointer was last over is where a screenshot goes (when the pointer is not on one).
    var autoMCP = false
    /// The chat window the pointer was last over (for at least a moment), and the one it is over now.
    private var lastChat: (pid: pid_t, windowID: CGWindowID)?
    private var pointerChat: (windowID: CGWindowID, since: Date)?
    /// The key combination for `PasteTrigger.shortcut`.
    var shortcut: HotKeySpec? { didSet { if shortcut != oldValue { hotKey?.unregister(); hotKey = nil; syncTriggers() } } }
    /// In the pointer-rest mode: a screenshot that has been waiting longer than this does not paste by itself any
    /// more; it needs a double-click in ChatGPT. nil = resting the pointer always pastes (for three minutes).
    var hoverMaxAge: TimeInterval? { didSet { syncTriggers() } }
    private var clickMonitor: Any?
    private var hotKey: GlobalHotKey?
    /// The system's corner preview is showing: a screenshot has been taken whose file is not saved yet.
    private var capturePending = false
    /// A click or shortcut trigger that came while that file was still on its way.
    private var earlyTrigger: (at: Date, byShortcut: Bool, duringCapture: Bool)?
    /// A screenshot that was to go into the chat WITHOUT being sent (a multi-capture, or the keypad's Paste key) and
    /// was left ready instead: picking it up by hover, click or shortcut does not send it either.
    private var keepUnsentID: Int?
    /// What the tech had on the clipboard before a saved screenshot was put there for pasting.
    private var borrow: (snapshot: ClipboardSnapshot, count: Int, token: Int)?
    private var nextBorrowToken = 1
    /// A screenshot taken while working in a ScreenConnect session goes into the chat and is SENT, with no
    /// pointer move, as long as a chat window is open on the same desktop.
    var autoSendFromSession = false {
        didSet {
            if autoSendFromSession, !oldValue { primeChatApps() }
            if !autoSendFromSession, oldValue {
                // Switched off: nothing waiting to send may still go.
                pendingSends.removeAll()
                deferredAutoSend = nil
                releaseChatApps()
            }
        }
    }
    /// The auto-send waiting to press Send in each chat window (by window): how many pictures and other composer
    /// buttons the box held once its paste had settled, and when that paste went in. A newer paste into the window
    /// replaces it (taking it over when it joins).
    private struct PendingSend { let token: Int; var images: Int; var extras: Int; var pastedAt: Date }
    private var pendingSends: [CGWindowID: PendingSend] = [:]
    /// Chat windows a screenshot was pasted into without being sent (multi-capture, the keypad's Paste key, a draft
    /// there): the tech is still gathering, so a later auto-send does not send for them.
    private var leftUnsent: Set<CGWindowID> = []
    /// Which paste holds `pasting`: only that paste may clear it (a waiting send finishing later must not).
    private var pasteGeneration = 0
    private var nextSendToken = 1
    /// A session screenshot that arrived while another paste was under way: pasted once that paste is done, if it
    /// is still the screenshot waiting.
    private var deferredAutoSend: (armedID: Int, returnTo: NSRunningApplication?, multi: Bool, at: Date, anywhere: Bool,
                                   backWindow: WindowUnderPointer?)?
    /// A keypad paste waiting for the session-window capture it started (or one already under way when the key was
    /// pressed), for up to 8 s. Only that capture goes into the chat app this way (sent or not), and only while the
    /// app that was in front at the press still is; the capture failing, Off or another key drops it.
    private struct KeyIntent {
        let send: Bool
        let at: Date
        /// The capture counts if it started at or after this.
        let since: Date
        let frontPID: pid_t?
    }
    private var keyIntent: KeyIntent?
    /// A keypad paste whose screenshot arrived while another paste was under way: it goes once that one is done.
    private var deferredKeyPaste: (armedID: Int, send: Bool, pressedAt: Date, frontPID: pid_t?)?
    /// When the screenshot tool (the area selection or the corner preview) was last seen on screen.
    private var lastCaptureToolAt = Date.distantPast
    private var captureToolUp = false
    /// The app in front when the screenshot tool last came up (where that screenshot was taken), and when: a file
    /// the corner preview held back lands seconds later, wherever the tech is by then.
    private var captureStarted: (inSession: Bool, at: Date)?
    /// Where the latest screenshot was taken, noted while its tool and corner preview were up: the app in front when
    /// the tool came up, that app's front window, and whether the pointer was on a chat window meanwhile.
    private var captureOrigin: (at: Date, app: NSRunningApplication?, windowID: CGWindowID?, chatSeen: Bool)?
    /// The app in front at the last look while the tool was not up.
    private var frontBeforeTool: NSRunningApplication?
    /// The latest screenshot file, whether or not it is still waiting: a second display's file of the same capture
    /// must not count as a screenshot of its own, even after the first was pasted.
    private var lastFile: (url: URL, at: Date)?
    /// The latest auto-send of a session screenshot: while it is waiting, or just after it went out, Paste and send
    /// has nothing new to send (it would capture and send the same screen again).
    private var recentSessionSend: (at: Date, token: Int, sent: Bool)?
    /// The keypad pastes a waiting screenshot only while it is this fresh; an older one is replaced by a new
    /// capture of the session window (when there is a session to capture).
    private let keyFreshness: TimeInterval = 60
    /// While an auto-paste of ours has the chat app in front (and just after), a screenshot still counts as taken
    /// in the session it came from.
    private var recentAutoPaste: (session: NSRunningApplication, chatPID: pid_t, until: Date)?
    private var launchObserver: NSObjectProtocol?
    /// The last moment a ScreenConnect session was the app in front (or its window was captured with the shortcut).
    private var sessionInFrontAt = Date.distantPast
    /// Multi-capture: every window capture (the ⇧⌘2 shortcut) goes straight into the LLM's message box, NOT sent,
    /// and focus comes back to the session, so several captures can be gathered into one message.
    var multiCapture = false
    private var sessionCaptureAt = Date.distantPast
    /// When the latest screenshot arrived: the keys and drag that took it are not the tech working in the chat app.
    private var lastScreenshotAt = Date.distantPast
    /// Called for every screenshot that arrives, before it is armed for pasting.
    var onScreenshot: ((ScreenshotRef) -> Void)?

    /// A screenshot older than this is never pasted. With the double-click rule on, an old screenshot cannot
    /// paste by accident, so it is kept ready for much longer.
    private var expiry: TimeInterval { hoverMaxAge == nil ? 180 : 1800 }
    private let tick: TimeInterval = 0.07
    /// The paste fires as soon as the pointer is seen on ChatGPT (one tick), the moment it arrives.
    private let dwellNeeded = 1

    init(state: AppState) { self.state = state }

    /// Starts (or switches to) a source. False when a screenshot folder cannot be watched.
    @discardableResult
    func start(source wanted: ScreenshotSource) -> Bool {
        if source == wanted, isHealthy { return true }
        stop()
        switch wanted {
        case .clipboard:
            clipboardWatcher.start()
        case .folder(let url):
            guard folderWatcher.start(folder: url) else { return false }
        }
        source = wanted
        // Remember where the pointer has been BEFORE a screenshot arrives, so a quick flick from the capture
        // straight onto ChatGPT still counts as "moved back to chat".
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.samplePointer() }
        }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        pointerTimer = t
        syncTriggers()
        primeChatApps()
        if launchObserver == nil {
            // ChatGPT opened (or reopened by its own update) after Speedy Bot: wake it once it is up.
            launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      PasteTarget.allCases.contains(where: { $0.needsAccessibilityWake && $0.matches(app) }) else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { MainActor.assumeIsolated { self?.primeChatApps() } }
            }
        }
        return true
    }

    func stop() {
        guard source != nil else { return }
        source = nil
        clipboardWatcher.stop()
        folderWatcher.stop()
        pointerTimer?.invalidate(); pointerTimer = nil
        capturePending = false
        earlyTrigger = nil
        disarm("stopped")
        // A paste may have just put a screenshot there for the chat app to read: give it the same moment the paste
        // itself waits before the tech's clipboard comes back.
        if let token = borrow?.token {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { MainActor.assumeIsolated { self.returnBorrowedClipboard(token: token) } }
        }
        syncTriggers()
        deferredAutoSend = nil
        keyIntent = nil
        // A send already waiting (the last screenshot of a session, an answer still coming) finishes on its own;
        // ChatGPT's flag goes off once nothing is waiting any more.
        releaseIfIdle()
    }

    /// Speedy Bot switched Off: nothing waiting may still be sent.
    func cancelPendingSends() {
        cancelKeyIntent("Speedy Bot off")
        guard !pendingSends.isEmpty || deferredAutoSend != nil else { return }
        SpeedyShared.log.notice("auto-send: \(self.pendingSends.count) waiting send(s) cancelled (Speedy Bot off)")
        pendingSends.removeAll()
        deferredAutoSend = nil
        releaseIfIdle()
    }

    /// False when the watched screenshot folder has gone away (renamed, deleted, unmounted) and must be found again.
    var isHealthy: Bool {
        if case .folder = source { return folderWatcher.isAlive }
        return source != nil
    }

    /// Whether the corner preview holds new screenshot files back (only relevant when watching a folder).
    private var previewDelaysFiles: Bool {
        if case .folder = source { return ScreencapturePrefs.thumbnailOn }
        return false
    }

    /// The one-press capture of the session window is, by definition, a screenshot taken from the session.
    func noteSessionCapture() { sessionInFrontAt = Date(); sessionCaptureAt = Date() }

    private func samplePointer() {
        if autoSendFromSession, let front = NSWorkspace.shared.frontmostApplication, FrontmostAppGate.isScreenConnect(front) {
            sessionInFrontAt = Date()
        }
        let toolUp = WindowHitTest.screenshotPreviewVisible()
        if toolUp {
            if !captureToolUp {
                let where_ = frontBeforeTool ?? NSWorkspace.shared.frontmostApplication
                captureStarted = (where_.map(FrontmostAppGate.isScreenConnect) ?? false, Date())
                captureOrigin = (Date(), where_, where_.flatMap { WindowHitTest.frontWindow(ofPID: $0.processIdentifier)?.windowID }, false)
            }
            // Not while a paste of ours has the chat in front (or just had): that is not where the tech took it.
            if pasteEnabled, autoMCP, autoSendFromSession, captureOrigin?.chatSeen == false, !pasting,
               recentAutoPaste.map({ Date() >= $0.until }) ?? true, chatSeenDuringCapture() {
                captureOrigin?.chatSeen = true
            }
            lastCaptureToolAt = Date()
        } else {
            frontBeforeTool = NSWorkspace.shared.frontmostApplication
        }
        captureToolUp = toolUp
        if previewDelaysFiles, toolUp != capturePending {
            capturePending = toolUp
            syncTriggers()
        }
        guard pasteEnabled, armed == nil else { return }   // while armed the hover timer keeps this up to date
        let target = targetUnderPointer()
        notePointerChat(target)
        if target == nil { lastSeenOffChatGPT = Date() }
    }

    /// Remembers the chat window the pointer rests on (a fifth of a second or more: not one it only crosses).
    private func notePointerChat(_ target: (app: NSRunningApplication, window: WindowUnderPointer)?) {
        guard let target else { pointerChat = nil; return }
        guard let current = pointerChat, current.windowID == target.window.windowID else {
            pointerChat = (target.window.windowID, Date())
            return
        }
        if Date().timeIntervalSince(current.since) >= 0.2 { lastChat = (target.app.processIdentifier, target.window.windowID) }
    }

    // MARK: triggers

    /// Clicks are only listened for, and the shortcut only claimed, while they can mean something: the click
    /// listener while pasting is on with a click trigger, the shortcut only while a screenshot is waiting or on
    /// its way (so the key combination keeps its normal meaning the rest of the time).
    private func syncTriggers() {
        let wantClicks = source != nil && pasteEnabled
            && (trigger == .doubleClick || trigger == .tripleClick || (trigger == .hover && hoverMaxAge != nil))
        if wantClicks, clickMonitor == nil {
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                let count = event.clickCount
                MainActor.assumeIsolated { self?.clicked(count: count) }
            }
        } else if !wantClicks, let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }

        let wantKey = (armed != nil || capturePending) && pasteEnabled && trigger == .shortcut && shortcut != nil
        if wantKey {
            if hotKey == nil, let shortcut {
                hotKey = GlobalHotKey(keyCode: shortcut.keyCode, carbonModifiers: shortcut.carbonModifiers) { [weak self] in self?.shortcutPressed() }
            }
            if hotKey?.register() != noErr {
                SpeedyShared.log.error("the paste shortcut could not be registered (already taken?)")
            }
        } else {
            hotKey?.unregister()
        }
    }

    /// A screenshot has been taken whose file is not there yet: a trigger now is meant for THAT screenshot,
    /// not for an older one that happens to be still waiting.
    private func noteEarlyTrigger(byShortcut: Bool) -> Bool {
        guard previewDelaysFiles, capturePending || armed == nil || (autoSendFromSession && newerScreenshotComing) else { return false }
        earlyTrigger = (Date(), byShortcut, capturePending || newerScreenshotComing)
        return true
    }

    private func clicked(count: Int) {
        guard count == (trigger == .tripleClick ? 3 : 2), pasteEnabled, !pasting else { return }
        let point = WindowHitTest.pointer()
        guard let target = targetUnderPointer(point), !isCovered(point, target.app, window: target.window.windowID) else { return }
        if noteEarlyTrigger(byShortcut: false) { return }
        // A click sends only a fresh screenshot (under a minute old, and never one left for a double-click because it
        // had got too old for hover): a double-click also selects a word.
        if let armed {
            let age = Date().timeIntervalSince(armed.at)
            paste(into: target.app, window: target.window, armed: armed, pointerMustStay: true,
                  thenSend: sendsWhenAsked(armed) && age < (trigger == .hover ? min(60, hoverMaxAge ?? 60) : 60), asked: .click(at: Date()))
        }
    }

    /// A newer screenshot is on its way: its tool or corner preview is up, or it closed a moment ago and its file is
    /// still being written (the keypad waits for the same).
    private var newerScreenshotComing: Bool {
        previewDelaysFiles && (capturePending || (lastCaptureToolAt > lastScreenshotAt && Date().timeIntervalSince(lastCaptureToolAt) < 3))
    }

    /// Auto-send for a paste asked for in the chat app (hover, click, shortcut), unless the screenshot was meant to
    /// stay unsent.
    private func sendsWhenAsked(_ armed: Armed) -> Bool { autoSendFromSession && keepUnsentID != armed.id }

    private func shortcutPressed() {
        guard !pasting else { return }
        if noteEarlyTrigger(byShortcut: true) { return }
        guard let armed else { return }
        guard let target = shortcutTarget() else {
            Toast.show("Open a \(PasteTarget.names(targets)) window first", seconds: 2.5)
            return
        }
        paste(into: target.app, window: target.window, armed: armed, pointerMustStay: false, thenSend: sendsWhenAsked(armed), asked: .shortcut)
    }

    /// The chat window under the pointer, else the frontmost window of whichever chosen chat app is open.
    private func shortcutTarget() -> (app: NSRunningApplication, window: WindowUnderPointer)? {
        if let target = targetUnderPointer() { return target }
        // Auto LLM: the chat window the pointer was last over, while it is still open (and a browser's still shows
        // the chat app's website).
        if autoMCP, let last = lastChat, let app = NSRunningApplication(processIdentifier: last.pid), !app.isTerminated {
            let window = WindowHitTest.window(id: last.windowID, ofPID: last.pid)
                ?? (PasteTarget.isBrowser(app) ? nil : WindowHitTest.frontWindow(ofPID: last.pid))
            if let window, PasteTarget.matching(app, window: window, in: targets) != nil { return (app, window) }
        }
        // Else the open chat window the priority order puts first.
        return preferredChatWindow()
    }

    /// Of the chat windows on screen (a chat app's, or a browser window showing a chat app's website), the one the
    /// priority order puts first: by chat app, then by where it is open (Grok's own app or a browser), then the one
    /// nearest the front.
    private func preferredChatWindow() -> (app: NSRunningApplication, window: WindowUnderPointer)? {
        var best: (rank: (Int, Int, Int), app: NSRunningApplication, window: WindowUnderPointer)?
        for (depth, window) in WindowHitTest.onScreenWindows().enumerated() {
            guard let app = NSRunningApplication(processIdentifier: window.ownerPID),
                  let target = PasteTarget.matching(app, window: window, in: targets) else { continue }
            let place = PasteTarget.isBrowser(app) ? (app.bundleIdentifier ?? "") : PasteTarget.appPlace
            let rank = (chatPriority.firstIndex(of: target) ?? 99, placePriority.firstIndex(of: place) ?? 99, depth)
            if best == nil || rank < best!.rank { best = (rank, app, window) }
        }
        return best.map { ($0.app, $0.window) }
    }

    /// The window list only knows ordinary windows. A menu, popover or floating panel over ChatGPT belongs to
    /// someone else, and accessibility can see that.
    private func isCovered(_ point: CGPoint, _ app: NSRunningApplication, window: CGWindowID) -> Bool {
        // Usually nothing is drawn over the window, and the window list says so at no cost. Only when something
        // is there does accessibility get asked what it is (that question can take a moment with a web-based app).
        guard WindowHitTest.somethingElseAbove(point, window: window, ownerPID: app.processIdentifier) else { return false }
        guard let owner = Paster.ownerPID(at: point), owner != app.processIdentifier else { return false }
        if !loggedOccluder {
            loggedOccluder = true
            SpeedyShared.log.notice("pointer is over ChatGPT but process \(owner) has something on top of it; not pasting there")
        }
        return true
    }

    // MARK: arming

    private func clipboardChanged(_ count: Int, isScreenshot: Bool) {
        guard isScreenshot else {
            // Types only (never the contents): shows why a capture was not recognised as a screenshot.
            let items = NSPasteboard.general.pasteboardItems ?? []
            let types = items.first?.types.map(\.rawValue).joined(separator: ", ") ?? "none"
            SpeedyShared.log.info("clipboard change \(count) is not a screenshot: \(items.count) item(s), types [\(types, privacy: .public)]")
            disarm("clipboard changed")
            return
        }
        let ref = ScreenshotRef.clipboard(changeCount: count)
        onScreenshot?(ref)
        // The picture is on the clipboard within a second of the capture.
        arm(ref, pointerMemory: 1.2)
        sendIfTakenInSession(within: 1.5)
    }

    /// The keypad's Paste / Paste-and-send keys: the screenshot goes into the chat app (and, for Paste and send, is
    /// sent the safe auto-send way, whether or not auto-send is switched on). A screenshot on its way is the one the
    /// key means (a capture of the session window under way, or a file the corner preview is holding back); else
    /// the one waiting, if it is under a minute old; else, when there is a session (`canCapture`), a new capture of
    /// its window (`capture` returns whether one started).
    func pasteFromKey(send: Bool, canCapture: Bool, captureInFlight: Bool, capture: () -> Bool) {
        guard pasteEnabled, source != nil else { Toast.show("Pasting screenshots is switched off in Speedy Bot", seconds: 2.5); return }
        guard !pasting else { Toast.show("A paste is already under way", seconds: 1.5); return }
        let now = Date()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let toolUp = capturePending || WindowHitTest.screenshotPreviewVisible()
        if toolUp || (lastCaptureToolAt > lastScreenshotAt && now.timeIntervalSince(lastCaptureToolAt) < 1.5) {
            // A screenshot is being taken or saved right now (the area selection, the corner preview, or the file
            // being written just after). The key does not wait for it (it would act seconds later, wherever the
            // tech is by then): press again once it is there.
            Toast.show("A screenshot is still being taken. Press again once it is saved", seconds: 2.5)
            return
        }
        if captureInFlight || (sessionCaptureAt > lastScreenshotAt && now.timeIntervalSince(sessionCaptureAt) < 3) {
            // The Capture key (or ⇧⌘2) was pressed a moment ago and its picture is not here yet: that one.
            setKeyIntent(KeyIntent(send: send, at: now, since: min(sessionCaptureAt, now), frontPID: front))
            return
        }
        if send, armed == nil, let recent = recentSessionSend, now.timeIntervalSince(recent.at) < 10,
           recent.sent || pendingSends.values.contains(where: { $0.token == recent.token }) {
            // The session screenshot just taken is already going out (auto-send): not a second capture of it.
            Toast.show(recent.sent ? "That screenshot was just sent" : "That screenshot is already being sent", seconds: 2)
            return
        }
        if let armed, stillValid(armed), now.timeIntervalSince(armed.at) < keyFreshness {
            keyIntent = nil
            wakeForKey(send: send)
            runKeyPaste(send: send, armed: armed, pressedAt: now)
        } else if canCapture {
            setKeyIntent(KeyIntent(send: send, at: now, since: now, frontPID: front))
            if !capture() { cancelKeyIntent("the capture did not start") }
        } else {
            Toast.show("No recent screenshot to paste", seconds: 2)
        }
    }

    /// In Auto just after a session closed: a fresh screenshot that arrived before it closed (or just after, the
    /// corner preview holding it back). The paste keys may use only that.
    func hasShotFromSession(closedAt closed: Date) -> Bool {
        guard let armed, stillValid(armed) else { return false }
        return armed.at <= closed.addingTimeInterval(15) && Date().timeIntervalSince(armed.at) < keyFreshness
    }

    /// The capture of the session window produced no picture: nothing is on its way from it.
    func noteSessionCaptureFailed() {
        sessionCaptureAt = .distantPast
        cancelKeyIntent("the capture failed")
    }

    /// Another key was pressed, the capture failed, or Speedy Bot was switched off: a keypad paste still waiting for
    /// its screenshot is dropped.
    func cancelKeyIntent(_ why: String) {
        deferredKeyPaste = nil
        guard keyIntent != nil else { return }
        keyIntent = nil
        SpeedyShared.log.notice("keypad: paste request dropped (\(why, privacy: .public))")
        releaseIfIdle()
    }

    private func setKeyIntent(_ intent: KeyIntent) {
        keyIntent = intent
        wakeForKey(send: intent.send)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.1) { MainActor.assumeIsolated { self.expireKeyIntent() } }
    }

    private func keyIntentLive(_ intent: KeyIntent, now: Date = Date()) -> Bool { now.timeIntervalSince(intent.at) < 8 }

    /// The screenshot a keypad paste was waiting for never came.
    private func expireKeyIntent() {
        guard let intent = keyIntent, !keyIntentLive(intent) else { return }
        keyIntent = nil
        SpeedyShared.log.notice("keypad: the capture the key was waiting for never arrived")
        Toast.show("The capture did not come, so nothing was pasted", seconds: 2.5)
        releaseIfIdle()
    }

    /// Reading the message box needs ChatGPT's tree, which is only kept up ahead of time while auto-send is on.
    private func wakeForKey(send: Bool) {
        guard send else { return }
        for app in NSWorkspace.shared.runningApplications where PasteTarget.matching(app, in: targets)?.needsAccessibilityWake == true {
            ChatSend.wakeAccessibility(pid: app.processIdentifier)
        }
    }

    /// A keypad paste whose screenshot came after the press: only if the app in front then still is (never pulling
    /// the chat app over some other app the tech has moved on to).
    private func runKeyPasteIfStillThere(send: Bool, armed: Armed, pressedAt: Date, frontPID: pid_t?) {
        if !send { keepUnsentID = armed.id }   // the keypad's Paste: stays unsent however it is picked up later
        if frontPID == nil || Date().timeIntervalSince(pressedAt) < 2 || NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPID {
            runKeyPaste(send: send, armed: armed, pressedAt: pressedAt)
        } else {
            SpeedyShared.log.notice("keypad: the tech moved on before the screenshot arrived; left ready to paste")
            Toast.show("Screenshot ready. Move to \(PasteTarget.names(targets)) to paste it", seconds: 2.5)
            releaseIfIdle()
        }
    }

    private func runKeyPaste(send: Bool, armed: Armed, pressedAt: Date) {
        if !send { keepUnsentID = armed.id }
        guard let target = shortcutTarget() else {
            Toast.show("Open \(PasteTarget.names(targets)) first", seconds: 2.5)
            releaseIfIdle()
            return
        }
        let session = NSWorkspace.shared.frontmostApplication.flatMap { FrontmostAppGate.isScreenConnect($0) ? $0 : nil }
        SpeedyShared.log.notice("keypad: pasting \(send ? "and sending" : "without sending", privacy: .public)")
        paste(into: target.app, window: target.window, armed: armed, pointerMustStay: false, thenSend: send, returnTo: session,
              keyPressedAt: pressedAt)
    }

    /// The screenshot that has just been armed was taken while the tech was in a ScreenConnect session, and a
    /// chat window is open on this desktop: paste it there and send it, without waiting for any trigger.
    private func sendIfTakenInSession(within memory: TimeInterval) {
        guard let armed else { return }
        // The keypad was waiting for this screenshot: it goes the way the key said, if the tech is still where the
        // key was pressed (never pulling the chat app over some other app they have moved on to).
        if let intent = keyIntent, keyIntentLive(intent) {
            // Only the capture of the session window the key is waiting for.
            if Date().timeIntervalSince(sessionCaptureAt) < 4, sessionCaptureAt >= intent.since {
                keyIntent = nil
                sessionCaptureAt = .distantPast   // that capture has arrived: no later screenshot is it
                if !intent.send { keepUnsentID = armed.id }
                if pasting {
                    deferredKeyPaste = (armed.id, intent.send, intent.at, intent.frontPID)
                } else {
                    runKeyPasteIfStillThere(send: intent.send, armed: armed, pressedAt: intent.at, frontPID: intent.frontPID)
                }
                return
            }
            // Not the one the key is waiting for: it keeps waiting, and this one goes the usual way.
        } else if keyIntent != nil {
            keyIntent = nil
            releaseIfIdle()
        }
        let front = NSWorkspace.shared.frontmostApplication
        var session = front.flatMap { FrontmostAppGate.isScreenConnect($0) ? $0 : nil }
        // An auto-paste of ours has the chat app in front for a moment: the tech is still in their session.
        var viaOurPaste = false
        if session == nil, let recent = recentAutoPaste, Date() < recent.until, !recent.session.isTerminated,
           front?.processIdentifier == recent.chatPID, recent.session.processIdentifier != recent.chatPID {
            session = recent.session
            viaOurPaste = true
        }
        let windowCapture = Date().timeIntervalSince(sessionCaptureAt) < 4
        if windowCapture { sessionCaptureAt = .distantPast }   // that capture has arrived: no later screenshot is it
        let multi = multiCapture && windowCapture
        if multi { keepUnsentID = armed.id }   // gathered to send by hand: never sent by a later hover, click or shortcut
        // A file the corner preview held back was taken where the screenshot tool came up, not where the tech is
        // now: it counts as the session's only if it was taken there.
        var takenInSession = true
        if previewDelaysFiles, case .file = armed.ref, !windowCapture, !viaOurPaste {
            takenInSession = captureStarted.map { $0.inSession && Date().timeIntervalSince($0.at) < 30 } ?? false
        }
        // Only a screenshot from a session that is still in front, or the session-window capture: a file that lands
        // seconds later, after the tech has moved on to another app, must not pull the chat app over it.
        let auto = autoSendFromSession && takenInSession && (viaOurPaste || Date().timeIntervalSince(sessionInFrontAt) < memory) && (session != nil || windowCapture)
        guard multi || auto else {
            if autoSendFromSession, takenInSession, session == nil, Date().timeIntervalSince(sessionInFrontAt) < memory {
                // Taken in the session, but the tech has left it since: it waits for a move to the chat app.
                SpeedyShared.log.notice("auto-send: the screenshot came after the tech left the session; left ready to paste")
                Toast.show("Screenshot ready. Move to \(PasteTarget.names(targets)) to paste it", seconds: 2.5)
                return
            }
            // Auto LLM with auto-send: a screenshot taken anywhere else goes straight to the chat the pointer was last
            // in, is sent, and the app the tech was in comes back.
            if let decided = lastChatTarget(front: front, armed: armed) {
                if pasting {
                    deferredAutoSend = (armed.id, decided.back, false, Date(), true, decided.backWindow)
                } else {
                    runLastChatPaste(decided.target, back: decided.back, backWindow: decided.backWindow)
                }
            }
            return
        }
        if pasting {
            // Another paste is under way; this one goes once that is done (if it is still the one waiting).
            deferredAutoSend = (armed.id, session, multi, Date(), false, nil)
            return
        }
        runSessionPaste(returnTo: session, multi: multi)
    }

    /// While a screenshot is being taken: the pointer on a chat window, or a chat in front (a chat app, or a browser
    /// window showing a chat website). Then that screenshot may be of the chat, and is not sent there by itself.
    private func chatSeenDuringCapture() -> Bool {
        if targetUnderPointer() != nil { return true }
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        if !PasteTarget.isBrowser(front) { return PasteTarget.matching(front, in: targets) != nil }
        guard let w = WindowHitTest.frontWindow(ofPID: front.processIdentifier) else { return false }
        return PasteTarget.matching(front, window: w, in: targets) != nil
    }

    /// The chat window the pointer was last in; before it has been in one since Speedy Bot started, or when that window
    /// has gone, that chat app's front window or else the open chat window the priority order puts first (a browser's
    /// only while it shows the chat app's website).
    private func lastChatWindow() -> (app: NSRunningApplication, window: WindowUnderPointer)? {
        if let last = lastChat, let app = NSRunningApplication(processIdentifier: last.pid), !app.isTerminated {
            let window = WindowHitTest.window(id: last.windowID, ofPID: last.pid)
                ?? (PasteTarget.isBrowser(app) ? nil : WindowHitTest.frontWindow(ofPID: last.pid))
            if let window, PasteTarget.matching(app, window: window, in: targets) != nil { return (app, window) }
        }
        return preferredChatWindow()
    }

    /// Auto LLM and auto-send both on, and a screenshot taken outside a session, in another app: where it goes (the
    /// chat last used), and the app and window to come back to. Never for a screenshot of the chat itself: not with
    /// the pointer on a chat window now or while the screenshot was being taken, nor with a chat in front (a chat app,
    /// or a browser window showing a chat website) now or when it was taken. Not from Speedy Bot's own window, and
    /// not for a saved file that only landed because a newer screenshot was started (that one is the one meant).
    private func lastChatTarget(front: NSRunningApplication?, armed: Armed)
        -> (target: (app: NSRunningApplication, window: WindowUnderPointer), back: NSRunningApplication, backWindow: WindowUnderPointer?)? {
        guard autoMCP, autoSendFromSession, pasteEnabled, let front, !front.isTerminated,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let target = lastChatWindow() else { return nil }
        if targetUnderPointer() != nil { return nil }
        let origin = captureOrigin.flatMap { Date().timeIntervalSince($0.at) < 30 ? $0 : nil }
        if origin?.chatSeen == true { return nil }
        if previewDelaysFiles, case .file = armed.ref, let origin, armed.at.timeIntervalSince(origin.at) < 1 { return nil }
        // A chat in front: the app itself, or the browser window the tech is in.
        func isChat(_ app: NSRunningApplication, windowID: CGWindowID?) -> Bool {
            guard PasteTarget.isBrowser(app) else { return PasteTarget.matching(app, in: targets) != nil }
            guard let w = windowID.flatMap({ WindowHitTest.window(id: $0, ofPID: app.processIdentifier) })
                    ?? WindowHitTest.frontWindow(ofPID: app.processIdentifier) else { return false }
            return w.windowID == target.window.windowID || PasteTarget.matching(app, window: w, in: targets) != nil
        }
        let frontWindow = WindowHitTest.frontWindow(ofPID: front.processIdentifier)
        if isChat(front, windowID: frontWindow?.windowID) { return nil }
        if let takenIn = origin?.app ?? frontBeforeTool, isChat(takenIn, windowID: origin?.app == nil ? nil : origin?.windowID) { return nil }
        // Another window of the browser the chat website is open in: that window comes back afterwards.
        let backWindow = front.processIdentifier == target.app.processIdentifier ? frontWindow : nil
        return (target, front, backWindow)
    }

    /// Pastes a screenshot taken outside a session into the chat last used and sends it; the app (and, in the chat's
    /// own browser, the window) the tech was in comes back. Decided when the screenshot came; a run held back behind
    /// another paste only finds the chat window again.
    private func runLastChatPaste(_ target: (app: NSRunningApplication, window: WindowUnderPointer)?, back: NSRunningApplication?,
                                  backWindow: WindowUnderPointer?) {
        guard autoMCP, autoSendFromSession, pasteEnabled, let armed, let target = target ?? lastChatWindow() else { return }
        let name = PasteTarget.matching(target.app, window: target.window, in: targets)?.title ?? "the chat"
        SpeedyShared.log.notice("Auto LLM: screenshot taken outside a session; pasting into \(name, privacy: .public) and sending")
        paste(into: target.app, window: target.window, armed: armed, pointerMustStay: false, thenSend: true, returnTo: back,
              asked: .lastChat, returnWindow: backWindow)
    }

    private func runSessionPaste(returnTo session: NSRunningApplication?, multi: Bool) {
        guard let armed else { return }
        guard let target = shortcutTarget() else {
            Toast.show("Open a \(PasteTarget.names(targets)) window to send screenshots to", seconds: 2.5)
            return
        }
        if multi {
            // A window capture with multi-capture on: into the message box, not sent, and back to the session.
            SpeedyShared.log.notice("window capture; pasting without sending (multi-capture)")
            paste(into: target.app, window: target.window, armed: armed, pointerMustStay: false, returnTo: session)
        } else {
            SpeedyShared.log.notice("screenshot was taken in a ScreenConnect session; pasting and sending")
            paste(into: target.app, window: target.window, armed: armed, pointerMustStay: false, thenSend: true, returnTo: session)
        }
    }

    private func fileArrived(_ url: URL) {
        let ref = ScreenshotRef.file(url)
        onScreenshot?(ref)
        // A capture of several displays saves one file per display, named alike ("… 9.15.32 PM.png", "… 9.15.32 PM
        // (2).png"); the first one (the main display) stays armed. Any other file is a screenshot of its own.
        if let last = lastFile, Date().timeIntervalSince(last.at) < 3, Self.sameCapture(last.url, url) { return }
        lastFile = (url, Date())
        // With the corner preview on, the file is only saved about five seconds after the capture, and by then
        // the tech may already be resting on ChatGPT. Look further back for "the pointer was somewhere else".
        arm(ref, pointerMemory: ScreencapturePrefs.thumbnailOn ? 8 : 1.5)
        sendIfTakenInSession(within: ScreencapturePrefs.thumbnailOn ? 9 : 2)
        if pasting { earlyTrigger = nil; return }

        // The tech already clicked or pressed the shortcut while the corner preview was holding this file back.
        let early = earlyTrigger
        earlyTrigger = nil
        guard let early, Date().timeIntervalSince(early.at) < 10, let armed, !pasting else { return }
        if early.byShortcut {
            if let target = shortcutTarget() {
                paste(into: target.app, window: target.window, armed: armed, pointerMustStay: false,
                      thenSend: early.duringCapture && sendsWhenAsked(armed), asked: .shortcut)
            }
        } else {
            let point = WindowHitTest.pointer()
            if let target = targetUnderPointer(point), !isCovered(point, target.app, window: target.window.windowID) {
                // Sent only when the click came while this screenshot was being taken (not one made before it).
                paste(into: target.app, window: target.window, armed: armed, pointerMustStay: true,
                      thenSend: early.duringCapture && sendsWhenAsked(armed), asked: .click(at: early.at))
            }
        }
    }

    nonisolated static func sameCapture(_ a: URL, _ b: URL) -> Bool {
        let stemA = a.deletingPathExtension().lastPathComponent, stemB = b.deletingPathExtension().lastPathComponent
        func base(_ s: String) -> String { s.replacingOccurrences(of: #" \(\d+\)$"#, with: "", options: .regularExpression) }
        return stemA != stemB && base(stemA) == base(stemB)
    }

    private func arm(_ ref: ScreenshotRef, pointerMemory: TimeInterval) {
        guard pasteEnabled else { return }
        lastScreenshotAt = Date()
        armed = Armed(id: nextID, ref: ref, at: Date())
        nextID += 1
        sawPointerElsewhere = Date().timeIntervalSince(lastSeenOffChatGPT) < pointerMemory
        dwellTicks = 0
        loggedOccluder = false
        state.armed = true
        let kind: String
        if case .file = ref { kind = "saved file" } else { kind = "clipboard" }
        SpeedyShared.log.notice("screenshot arrived (\(kind, privacy: .public)); trigger=\(self.trigger.rawValue, privacy: .public); pointer was elsewhere=\(self.sawPointerElsewhere)")
        primeChatApps()
        primeBrowsers()
        startHoverTimer()
        syncTriggers()
    }

    private func disarm(_ why: String) {
        hoverTimer?.invalidate(); hoverTimer = nil
        deferredAutoSend = nil
        deferredKeyPaste = nil
        guard armed != nil else { return }
        armed = nil
        state.armed = false
        SpeedyShared.log.notice("disarmed: \(why, privacy: .public)")
        syncTriggers()
    }

    private func startHoverTimer() {
        guard hoverTimer == nil else { return }
        let t = Timer(timeInterval: tick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.hoverTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        hoverTimer = t
    }

    // MARK: hover

    /// The window under the pointer, if it belongs to one of the chosen chat apps.
    private func targetUnderPointer(_ point: CGPoint = WindowHitTest.pointer()) -> (app: NSRunningApplication, window: WindowUnderPointer)? {
        guard let w = WindowHitTest.windowUnder(point), w.bounds.width >= 200, w.bounds.height >= 120,
              let app = NSRunningApplication(processIdentifier: w.ownerPID), PasteTarget.matching(app, window: w, in: targets) != nil else { return nil }
        return (app, w)
    }

    private func stillValid(_ armed: Armed) -> Bool {
        switch armed.ref {
        case .clipboard(let count): return NSPasteboard.general.changeCount == count
        case .file(let url): return FileManager.default.fileExists(atPath: url.path)
        }
    }

    private func hoverTick() {
        guard let armed, !pasting else { return }
        if Date().timeIntervalSince(armed.at) > expiry { disarm("expired"); return }
        if !stillValid(armed) { disarm("screenshot no longer there"); return }

        // Keep track of where the pointer has been whatever the trigger is: the next screenshot needs to know.
        let point = WindowHitTest.pointer()
        let underPointer = targetUnderPointer(point)
        notePointerChat(underPointer)
        guard let target = underPointer else {
            sawPointerElsewhere = true
            lastSeenOffChatGPT = Date()
            dwellTicks = 0
            return
        }

        guard trigger == .hover else { return }   // the other triggers paste from a click or a key, not from here
        if let hoverMaxAge, Date().timeIntervalSince(armed.at) > hoverMaxAge { return }   // too old: double-click only
        // "Moves back to chat": the pointer must have been somewhere else since the screenshot was taken.
        guard sawPointerElsewhere else { return }
        // Dragging something across the window is not "coming back to chat".
        if CGEventSource.buttonState(.hidSystemState, button: .left) || CGEventSource.buttonState(.hidSystemState, button: .right) {
            dwellTicks = 0
            return
        }
        // With auto-send on, never the older screenshot while a newer one is being taken (its corner preview up):
        // that one is the one the tech means, and it replaces this one when it lands.
        if autoSendFromSession, newerScreenshotComing {
            dwellTicks = 0
            return
        }
        dwellTicks += 1
        guard dwellTicks >= dwellNeeded else { return }
        if isCovered(point, target.app, window: target.window.windowID) {
            dwellTicks = 0
            return
        }
        SpeedyShared.log.notice("pointer moved onto \(PasteTarget.matching(target.app, window: target.window, in: self.targets)?.title ?? "the chat app", privacy: .public); pasting\(self.autoSendFromSession ? " and sending" : "", privacy: .public)")
        // With auto-send on, a screenshot pasted by moving onto the chat (or a double-click, or the shortcut) is sent
        // too, with the same checks as one from a session; the tech is in the chat app, so nothing is handed back.
        paste(into: target.app, window: target.window, armed: armed, pointerMustStay: true, thenSend: sendsWhenAsked(armed), asked: .hover)
    }

    // MARK: paste

    /// Puts back what the tech had copied before a saved screenshot was put on the clipboard for pasting, unless
    /// they have copied something else since.
    private func returnBorrowedClipboard(token: Int? = nil) {
        guard let borrow, token == nil || token == borrow.token else { return }
        self.borrow = nil
        if NSPasteboard.general.changeCount == borrow.count { ClipboardSwap.restore(borrow.snapshot) }
    }

    /// Sends what was pasted, as soon as it is safe, by pressing the app's own Send button (which works with the
    /// app in the background). It stands down, leaving everything in the box for the tech, as soon as anything
    /// suggests the message is no longer just the screenshot: text in the box, more pictures than were pasted, the
    /// box replaced (another conversation), the tech working in the chat app, a newer paste into the window, or
    /// auto-send switched off. Counted as sent only when an answer starts or the Send button goes away (an empty
    /// box). Never presses Return. Returns whether it was sent.
    /// `returnTo`: the session the tech was handed back to (`handedBack`), or would have been. `byKey`: the keypad's
    /// Paste and send asked for this one, so it goes whether or not auto-send is switched on.
    private func send(in app: NSRunningApplication, window: CGWindowID, composer: Composer, baselineImages: Int,
                      baselineExtras: Int, relocations: Int, handoff: Date, handedBack: Bool, returnTo: NSRunningApplication?,
                      token: Int, byKey: Bool, clipboardNote: Bool = false) async -> Bool {
        let name = PasteTarget.matching(app, in: targets)?.title ?? "the chat"
        let pid = app.processIdentifier
        let started = ContinuousClock.now
        func elapsed() -> Double { Double((ContinuousClock.now - started) / .milliseconds(1)) / 1000 }
        func ms() -> Int { Int(elapsed() * 1000) }
        func stillOurs() -> Bool { pendingSends[window]?.token == token && (autoSendFromSession || byKey) && pasteEnabled }
        func finish(_ sent: Bool, _ why: String, toast: String?) -> Bool {
            if pendingSends[window]?.token == token { pendingSends[window] = nil }
            if recentSessionSend?.token == token { recentSessionSend = sent ? (Date(), token, true) : nil }
            SpeedyShared.log.notice("auto-send: \(why, privacy: .public) at \(ms()) ms")
            if let toast { Toast.show(clipboardNote ? "\(toast). It is now on your clipboard too" : toast, seconds: sent && !clipboardNote ? 1.4 : 4) }
            releaseIfIdle()
            return sent
        }
        let notSent = "Screenshot pasted into \(name), not sent. Send it from \(name)"
        let leftForTech = "Screenshot left in \(name), not sent"
        var imagesBase = baselineImages, extrasBase = baselineExtras
        // The tech is in the chat app doing something: after being handed back to the session, coming back to
        // the chat app at all (another conversation, another window, a file) makes it theirs; otherwise any key,
        // click or drag in the chat app does. "Coming back" needs the chat app to have been seen behind the session
        // first (right after the hand-back it still reads as the one in front), and is only decided a second later:
        // when the session is closing, macOS brings the chat app forward by itself, and then only input there
        // counts. A paste of ours under way (which brings the chat app forward) does not count, and neither do the
        // keys that took a screenshot: input followed within 1.5 s by a screenshot arriving, or within 1 s by the
        // screenshot tool coming up (choosing an area can take a while; Esc there is not work in the chat either).
        // Any other input counts once 2 s have passed; until then the send waits.
        enum ChatActivity { case none, maybe, working }
        var leftChat = false                // the chat app has been seen behind another app since the paste
        var chatInFront = true              // as last seen
        var chatInFrontSince = handoff      // since when the chat app has been in front this time
        var inputBaseline = handoff         // input before this does not count
        var chatInputAt: Date?              // the first input in the chat app since then
        var captureToolSeenAt: Date?        // when the screenshot tool was first seen up after that input
        var toolWasUp = false               // the screenshot tool, as last seen
        var toolUpBeforeInput = false       // it was already up (an earlier screenshot) when that input came
        func sessionGone() -> Bool {
            guard let session = returnTo else { return true }
            if session.isTerminated || kill(session.processIdentifier, 0) != 0 { return true }
            return !SessionWindows.hasWindow(pid: session.processIdentifier)
        }
        func chatActivity() -> ChatActivity {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard front == pid else {
                if front != nil { leftChat = true; chatInFront = false }
                return .none
            }
            if !chatInFront {
                chatInFront = true
                chatInFrontSince = Date()
                inputBaseline = max(inputBaseline, chatInFrontSince)
                chatInputAt = nil
                captureToolSeenAt = nil
                toolWasUp = WindowHitTest.screenshotPreviewVisible()
            }
            guard !pasting else { return .none }
            let now = Date()
            if handedBack, leftChat {
                if now.timeIntervalSince(chatInFrontSince) < 1 { return .maybe }
                if !sessionGone() { return .working }
            }
            let toolUp = WindowHitTest.screenshotPreviewVisible()
            defer { toolWasUp = toolUp }
            let lastInput = now.addingTimeInterval(-Self.secondsSinceInput())
            if chatInputAt == nil, lastInput > inputBaseline { chatInputAt = lastInput; toolUpBeforeInput = toolWasUp }
            guard let first = chatInputAt else { return .none }
            // With an earlier screenshot's tool (its corner preview) already up, the input cannot be told apart
            // from work in the chat app: it counts.
            if !toolUpBeforeInput {
                if toolUp, captureToolSeenAt == nil { captureToolSeenAt = now }
                let tookScreenshot = captureToolSeenAt.map { $0.timeIntervalSince(first) <= 1 } ?? false
                if lastScreenshotAt > first, lastScreenshotAt.timeIntervalSince(first) <= 1.5 || tookScreenshot {
                    inputBaseline = lastScreenshotAt
                    chatInputAt = nil
                    captureToolSeenAt = nil
                    return Self.input(since: inputBaseline) ? .maybe : .none
                }
                if tookScreenshot {
                    if toolUp { return now.timeIntervalSince(first) < 60 ? .maybe : .working }
                    inputBaseline = now   // the tool closed with no screenshot (Esc)
                    chatInputAt = nil
                    captureToolSeenAt = nil
                    return .none
                }
            }
            return now.timeIntervalSince(first) < 2 ? .maybe : .working
        }
        var lastProgress = 0.0          // reset while an answer is in progress
        var unreadableSince: Double?
        var presses = 0
        // A drag since the paste that was not taking a screenshot may have dropped a file onto the window: from then
        // on nothing new in the box is taken in as the screenshot's own.
        var takeInFrozen = false
        var dragsCheckedTo = pendingSends[window]?.pastedAt ?? handoff
        while true {
            if droppedSomething(since: dragsCheckedTo) { takeInFrozen = true }
            dragsCheckedTo = Date()
            guard stillOurs() else {
                // Taken over by a newer paste into this window, or cancelled (switched off, a paste by hand).
                let takenOver = pendingSends[window].map { $0.token != token } ?? false
                return finish(false, takenOver ? "stood down: a newer paste into this window" : "stood down: cancelled",
                              toast: !takenOver && byKey ? notSent : nil)
            }
            let activity = chatActivity()
            if activity == .working { return finish(false, "the tech is working in the chat app; left for them", toast: leftForTech) }
            if activity == .maybe || pasting {
                // Maybe the next screenshot on its way, or a paste of ours under way that may join this send.
                if elapsed() > 120 { return finish(false, "still busy after 120 s; not sent", toast: notSent) }
                lastProgress = elapsed()
                try? await Task.sleep(for: .milliseconds(150))
                continue
            }
            let s = await Task.detached { composer.read() }.value
            guard let typed = s.typed else {
                // The box could not be read (the page re-drawing, the app busy): give it a moment before giving up.
                if unreadableSince == nil { unreadableSince = elapsed() }
                if elapsed() - (unreadableSince ?? 0) > 3 { return finish(false, "message box unreadable; not sent", toast: notSent) }
                try? await Task.sleep(for: .milliseconds(150))
                continue
            }
            unreadableSince = nil
            if !typed.isEmpty { return finish(false, "text in the box; left for the tech", toast: leftForTech) }
            if composer.relocations != relocations { return finish(false, "the message box was replaced (another chat?)", toast: notSent) }
            // The picture may still be settling into the box (its chip appears and changes as it uploads, which keeps
            // Send greyed out): take that in for 1.5 s, and up to 4 s while the upload runs as long as no mouse button
            // has gone down since the paste, never after a drag that may have dropped something; and let a screenshot
            // that joins this send know.
            let pastedAt = pendingSends[window]?.pastedAt ?? handoff
            if !takeInFrozen,
               elapsed() < 1.5 || (elapsed() < 4 && !s.streaming && s.sendButton != nil && s.sendEnabled == false && !Self.mouseInput(since: pastedAt)) {
                imagesBase = max(imagesBase, s.images)
                extrasBase = max(extrasBase, s.extras)
                if stillOurs() { pendingSends[window]?.images = imagesBase; pendingSends[window]?.extras = extrasBase }
            } else if s.images > imagesBase || s.extras > extrasBase {
                SpeedyShared.log.notice("auto-send: composer buttons = [\(s.buttons.joined(separator: ", "), privacy: .public)]")
                return finish(false, "more pictures or files in the box; left for the tech", toast: leftForTech)
            }
            if s.streaming {
                lastProgress = elapsed()
            } else if s.sendButton != nil, s.sendEnabled == true {
                // Last look right before pressing: nothing may have changed in between.
                let fresh = await Task.detached { composer.read() }.value
                if stillOurs(), !pasting, chatActivity() == .none, fresh.typed == "", !fresh.streaming, fresh.sendEnabled == true,
                   fresh.images <= imagesBase, fresh.extras <= extrasBase, composer.relocations == relocations, let button = fresh.sendButton {
                    presses += 1
                    let accepted = await Task.detached { ChatSend.press(SendButton(element: button)) }.value
                    if await confirmSent(composer, window: window, token: token) {
                        return finish(true, "sent (button)", toast: "Screenshot sent to \(name)")
                    }
                    if !stillOurs() { continue }
                    SpeedyShared.log.notice("auto-send: press \(presses) not confirmed (accepted=\(accepted))")
                    if presses >= 2 {
                        return finish(false, "Send pressed but not confirmed", toast: "Screenshot pasted into \(name); it may not have sent. Check \(name)")
                    }
                    continue
                }
            }
            // Waiting for the upload to finish (Send disabled) or for an answer to end (Stop showing).
            if elapsed() - lastProgress > 15 || elapsed() > 120 {
                SpeedyShared.log.notice("auto-send: composer buttons = [\(s.buttons.joined(separator: ", "), privacy: .public)]")
                return finish(false, "the Send button never became ready", toast: notSent)
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    /// After a press: an answer starts, or the Send button goes away (it is only there while the box holds
    /// something), within a few seconds. Gives up at once when a newer paste has taken over.
    private func confirmSent(_ composer: Composer, window: CGWindowID, token: Int) async -> Bool {
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(150))
            guard pendingSends[window]?.token == token else { return false }
            let s = await Task.detached { composer.read() }.value
            if s.streaming { return true }
            if s.typed == "", s.sendButton == nil { return true }
        }
        return false
    }

    /// A key, click or drag (hardware) since then.
    private static func input(since: Date) -> Bool {
        let gone = Date().timeIntervalSince(since)
        guard gone > 0 else { return false }
        for type in [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged]
            where CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type) < gone {
            return true
        }
        return false
    }

    /// A drag (hardware) since then that was not choosing a screenshot area: it may have dropped a file somewhere.
    private func droppedSomething(since: Date) -> Bool {
        let gone = Date().timeIntervalSince(since)
        guard gone > 0 else { return false }
        let dragged = [CGEventType.leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            .contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < gone }
        guard dragged else { return false }
        let toolAround = WindowHitTest.screenshotPreviewVisible() || Date().timeIntervalSince(lastCaptureToolAt) < 0.6
        return !toolAround
    }

    /// A mouse button pressed, or a drag, (hardware) since then: the only way a file can be dropped onto a window.
    private static func mouseInput(since: Date) -> Bool {
        let gone = Date().timeIntervalSince(since)
        guard gone > 0 else { return false }
        return [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged]
            .contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < gone }
    }

    /// How long ago the latest key, click or drag (hardware) was.
    private static func secondsSinceInput() -> TimeInterval {
        [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged]
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
    }

    /// Has ChatGPT and Claude build their accessibility trees ahead of time, so an auto-send can read the message box
    /// straight away. Never brings the app forward. Only those two need (and get) this, and only while auto-send runs.
    func primeChatApps() {
        guard autoSendFromSession, pasteEnabled, source != nil, targets.contains(where: \.needsAccessibilityWake) else { return }
        for app in NSWorkspace.shared.runningApplications where PasteTarget.matching(app, in: targets)?.needsAccessibilityWake == true {
            ChatSend.wakeAccessibility(pid: app.processIdentifier)
        }
    }

    /// At launch: ChatGPT's flag left on by an earlier run becomes this run's, and goes off at once unless auto-send
    /// can use it.
    func adoptLeftoverWake() {
        ChatSend.adoptLeftovers()
        releaseIfIdle()
    }

    /// Chromium browsers woken for a chat website, and until when they stay so (building the page takes Chrome
    /// about 3 s, so it is kept for the next screenshot for two minutes).
    private var browserAwakeUntil: [pid_t: Date] = [:]

    private func wakeBrowser(_ app: NSRunningApplication) {
        ChatSend.wakeAccessibility(pid: app.processIdentifier)
        browserAwakeUntil[app.processIdentifier] = Date().addingTimeInterval(120)
    }

    /// A screenshot has come and auto-send may send it: a Chromium browser showing a chat website starts building
    /// its page now, so the paste does not have to wait for it.
    private func primeBrowsers() {
        guard autoSendFromSession, pasteEnabled else { return }
        var seen = Set<pid_t>()
        for window in WindowHitTest.onScreenWindows() where !seen.contains(window.ownerPID) {
            guard let app = NSRunningApplication(processIdentifier: window.ownerPID), PasteTarget.showsPageOnlyWhenAsked(app),
                  PasteTarget.matching(app, window: window, in: targets) != nil else { continue }
            seen.insert(window.ownerPID)
            wakeBrowser(app)
            releaseBrowserSoon(app)
        }
    }

    /// A woken browser's switch goes off again once it has not been needed for two minutes and no paste is under way.
    private func releaseBrowserSoon(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        browserAwakeUntil[pid] = max(browserAwakeUntil[pid] ?? .distantPast, Date().addingTimeInterval(120))
        DispatchQueue.main.asyncAfter(deadline: .now() + 121) {
            MainActor.assumeIsolated {
                guard let until = self.browserAwakeUntil[pid] else { return }
                if self.pasting || Date() < until { self.releaseBrowserSoon(app); return }
                self.browserAwakeUntil[pid] = nil
                ChatSend.releaseAccessibility(pid: pid)
            }
        }
    }

    /// Auto-send is off or Speedy Bot is stopping: ChatGPT no longer needs its tree kept up for us.
    private func releaseChatApps() { ChatSend.releaseAccessibility() }

    /// The chat apps' flag goes off once nothing is waiting to send and auto-send cannot run (stopped, paste off,
    /// auto-send off, or ChatGPT not among the chat apps).
    private func releaseIfIdle() {
        // A paste under way, or one the keypad has asked for, may still need to read the message box.
        let keyWaiting = keyIntent.map { keyIntentLive($0) } ?? false
        guard pendingSends.isEmpty, !pasting, !keyWaiting else { return }
        if source == nil || !pasteEnabled || !autoSendFromSession || !targets.contains(where: \.needsAccessibilityWake) { releaseChatApps() }
    }

    /// The paste `generation` is finished (or abandoned): a session screenshot that came in meanwhile goes now,
    /// if the tech is still where it was taken and has not started something else since.
    private func donePasting(_ generation: Int) {
        guard generation == pasteGeneration, pasting else { return }
        pasting = false
        // A keypad paste whose screenshot came in meanwhile goes first, the way the key said.
        if let key = deferredKeyPaste {
            deferredKeyPaste = nil
            deferredAutoSend = nil
            if let armed, armed.id == key.armedID, Date().timeIntervalSince(key.pressedAt) < 30 {
                runKeyPasteIfStillThere(send: key.send, armed: armed, pressedAt: key.pressedAt, frontPID: key.frontPID)
            } else {
                releaseIfIdle()
            }
            return
        }
        guard let deferred = deferredAutoSend else { releaseIfIdle(); return }
        deferredAutoSend = nil
        guard armed?.id == deferred.armedID, Date().timeIntervalSince(deferred.at) < 15 else { releaseIfIdle(); return }
        if !stillThere(deferred.returnTo) {
            SpeedyShared.log.notice("auto-send: the tech moved on before the held-back screenshot's turn; left ready to paste")
            Toast.show("Screenshot ready. Move to \(PasteTarget.names(targets)) to paste it", seconds: 2.5)
            releaseIfIdle()
            return
        }
        if deferred.anywhere {
            runLastChatPaste(nil, back: deferred.returnTo, backWindow: deferred.backWindow)
        } else {
            runSessionPaste(returnTo: deferred.returnTo, multi: deferred.multi)
        }
    }

    /// Why auto-send may not send into a message box that reads like this before its paste, or nil when it may:
    /// "unreadable", or "draft" (text, pictures or files the tech put there). `ours`: what an auto-send still waiting
    /// in that window left there (this paste joins it). A Send button means the box holds something; while an
    /// answer runs the Send button is hidden, so any composer button beyond its fixed ones (an attachment's
    /// "remove …") counts. The picture count is not used: ChatGPT shows a picture of its own near an empty box
    /// (measured: 1 with nothing in it). `--check-chat` asks the same question of the box as it is now.
    nonisolated static func sendBlocker(_ before: ComposerState, ours: (images: Int, extras: Int)?) -> String? {
        guard let typed = before.typed else { return "unreadable" }
        if !typed.isEmpty { return "draft" }
        if let ours, before.images <= ours.images, before.extras <= ours.extras { return nil }
        if (!before.streaming && before.sendButton != nil) || (before.streaming && before.extras > 0) { return "draft" }
        return nil
    }

    /// A paste from a session that is not handing over to a send: the session comes back to the front (after a
    /// moment for the picture to land), so the tech's next keys do not go into the chat app's message box.
    private func giveSessionBack(_ session: NSRunningApplication?, from chat: NSRunningApplication, window: WindowUnderPointer? = nil) {
        guard let session, !session.isTerminated else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            MainActor.assumeIsolated {
                guard !session.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier == chat.processIdentifier else { return }
                if let window, window.ownerPID == session.processIdentifier { Paster.raise(pid: session.processIdentifier, window: window) }
                Paster.bringBack(session)
            }
        }
    }

    /// The tech is still where the screenshot was taken: that session in front, or the chat app an auto-paste of
    /// ours has just brought forward over it.
    private func stillThere(_ session: NSRunningApplication?) -> Bool {
        guard let session else { return true }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if front == session.processIdentifier { return true }
        guard let recent = recentAutoPaste else { return false }
        return Date() < recent.until && front == recent.chatPID && recent.session.processIdentifier == session.processIdentifier
    }

    private func paste(into app: NSRunningApplication, window: WindowUnderPointer, armed: Armed, pointerMustStay: Bool,
                       thenSend: Bool = false, returnTo: NSRunningApplication? = nil, keyPressedAt: Date? = nil,
                       asked: ChatAsk? = nil, returnWindow: WindowUnderPointer? = nil) {
        // A multi-capture or the keypad's Paste key: if this is held back and left ready, it stays unsent.
        if !thenSend, returnTo != nil || keyPressedAt != nil { keepUnsentID = armed.id }
        let clickedAt: Date = { if case .click(let at) = asked { return at } else { return .distantPast } }()
        pasteGeneration += 1
        let generation = pasteGeneration
        pasting = true
        hoverTimer?.invalidate(); hoverTimer = nil
        Task { @MainActor in
            let target = PasteTarget.matching(app, window: window, in: self.targets)
            let name = target?.title ?? "the chat"
            let windowID = window.windowID
            var borrowToken: Int?
            /// Back to where the tech was: the app, and in the chat's own browser the window they were in.
            @MainActor func handBack(_ back: NSRunningApplication) {
                if let returnWindow, returnWindow.ownerPID == back.processIdentifier, !back.isTerminated {
                    Paster.raise(pid: back.processIdentifier, window: returnWindow)
                }
                Paster.bringBack(back)
            }

            /// Not now after all: the screenshot stays ready for a move to the chat app. If an earlier paste of ours
            /// left the chat app in front over the session, the session comes back.
            @MainActor func leaveReady(_ why: String, toast: String?) {
                SpeedyShared.log.notice("auto-send: \(why, privacy: .public); left ready to paste")
                if let borrowToken { self.returnBorrowedClipboard(token: borrowToken) }
                if let returnTo, !returnTo.isTerminated, let recent = self.recentAutoPaste, recent.chatPID == app.processIdentifier,
                   Date() < recent.until.addingTimeInterval(5), NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                    handBack(returnTo)
                }
                if let toast { Toast.show(toast, seconds: 2.5) }
                if self.armed?.id == armed.id { self.dwellTicks = 0; self.startHoverTimer() }
                self.donePasting(generation)
            }
            let ready = "Screenshot ready. Move to \(name) to paste it"
            @MainActor func stillWanted() -> Bool { self.pasteEnabled && self.source != nil && (!thenSend || keyPressedAt != nil || self.autoSendFromSession) }
            /// Typing, clicking or scrolling in the last half second; or taking the next screenshot (its tool up, or
            /// a modifier key held for its shortcut).
            @MainActor func busy() -> (working: Bool, capturing: Bool) {
                let working = Self.secondsSinceInput() < 0.5
                    || CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .scrollWheel) < 0.5
                let capturing = WindowHitTest.screenshotPreviewVisible()
                    || !CGEventSource.flagsState(.hidSystemState).intersection([.maskCommand, .maskShift, .maskControl, .maskAlternate]).isEmpty
                return (working, capturing)
            }

            // Nor while Speedy Bot itself is typing there: the chat app coming forward would cut the text off halfway.
            let cameAt = Date()
            while self.state.workingInSession, Date().timeIntervalSince(cameAt) < 90 { try? await Task.sleep(for: .milliseconds(100)) }
            let waitedForTyping = Date().timeIntervalSince(cameAt) > 0.05
            if waitedForTyping { SpeedyShared.log.notice("auto-send: waited for the typing in the session to finish") }

            // Never pull the chat app forward over the tech's work in the session (their next keys would land in its
            // message box): wait until they have not typed, clicked or scrolled for half a second (until 3 s after
            // the screenshot came, or the key was pressed), or finished taking the next screenshot (until 10 s; that
            // one then joins this). Otherwise the screenshot stays ready. Nothing is put on the clipboard while
            // waiting. The same is checked again right before the paste keystroke.
            var quietSince = Date()
            if returnTo != nil {
                let from = waitedForTyping ? Date() : keyPressedAt ?? armed.at
                var b = busy()
                while b.working || b.capturing, Date().timeIntervalSince(from) < (b.capturing ? 10 : 3) {
                    try? await Task.sleep(for: .milliseconds(100))
                    b = busy()
                }
                quietSince = Date()
                if b.working || b.capturing {
                    leaveReady(b.capturing ? "the next screenshot is still being taken" : "the tech is busy in the session", toast: ready)
                    return
                }
                if !self.stillThere(returnTo) { leaveReady("the tech moved on", toast: ready); return }
                if !stillWanted() { leaveReady("switched off", toast: nil); return }
            }
            if case .clipboard(let count) = armed.ref, NSPasteboard.general.changeCount != count {
                // A newer screenshot (or a copy) has replaced it on the clipboard: nothing of it is left to paste.
                if self.armed?.id == armed.id { self.disarm("clipboard changed") }
                if thenSend { Toast.show("That screenshot was replaced on the clipboard before it could be pasted", seconds: 2.5) }
                self.donePasting(generation)
                return
            }

            // A saved file has to be put on the clipboard for the paste. What the tech had copied is kept and
            // put back afterwards, because in this mode a screenshot is not supposed to touch the clipboard.
            let expected: Int
            var clipboardReplaced = false
            switch armed.ref {
            case .clipboard(let count):
                expected = count
            case .file(let url):
                guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                    if self.armed?.id == armed.id { self.disarm("screenshot file could not be read") }
                    self.donePasting(generation)
                    return
                }
                // If an earlier screenshot is still sitting on the clipboard from the paste before, what has to
                // come back in the end is what the tech had before THAT one, not the earlier screenshot.
                let original: ClipboardSnapshot?
                if let earlier = self.borrow, NSPasteboard.general.changeCount == earlier.count {
                    original = earlier.snapshot
                } else {
                    original = ClipboardSwap.snapshot()
                }
                expected = ClipboardSwap.putImage(data, fileExtension: url.pathExtension)
                if let original {
                    self.borrow = (original, expected, self.nextBorrowToken)
                    borrowToken = self.nextBorrowToken
                    self.nextBorrowToken += 1
                } else {
                    self.borrow = nil
                    clipboardReplaced = true   // too big to set aside, or macOS will not let it be read quietly
                    SpeedyShared.log.notice("the clipboard could not be set aside; it now holds the screenshot")
                }
            }

            // Chrome (and the other Chromium browsers): its page is asked for now, with up to 2 s to be built, so the
            // message box can be found, given the keyboard and read; the switch goes off again after this paste.
            var wokeBrowser = false
            defer { if wokeBrowser { self.releaseBrowserSoon(app) } }
            if PasteTarget.showsPageOnlyWhenAsked(app), target != nil {
                wokeBrowser = true
                self.wakeBrowser(app)
                let probe = Composer(pid: app.processIdentifier, windowID: windowID)
                // Chrome takes about 3 s to build the page the first time; a paste that only pastes does not wait.
                let tries = thenSend ? 25 : 1
                let ready = await Task.detached { () -> Bool in
                    for _ in 0..<tries {
                        if probe.read().text != nil { return true }
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                    return false
                }.value
                SpeedyShared.log.notice("browser: \(app.localizedName ?? "the browser", privacy: .public) page \(ready ? "readable" : "not readable", privacy: .public)")
            }

            /// The tech's clipboard could not be set aside (it now holds the screenshot): every message about a paste
            /// that was to be sent says so.
            @MainActor func withNote(_ text: String) -> String {
                clipboardReplaced && thenSend ? "\(text). It is now on your clipboard too" : text
            }

            // Auto-send must never send anything the tech has put in the box, so the message box of this very window
            // is read first: any typed text, or pictures and files other than our own auto-send still waiting there,
            // mean paste only. A box that cannot be read within 3 s (the tree still waking) also means paste only.
            var sendPlan: Composer?
            var notSentWhy = ""
            var lookRelocations = 0
            // Claude's message box cannot always be read (its app stopped showing its contents to accessibility in Nov
            // 2026 and shows them again since December, but not always at the first look), and a chat website in a browser is not known well
            // enough to read its Send button. There auto-send pastes and presses Return, as the tech chose: whatever
            // is in the box goes with it (only text seen in it holds the Return back), and the send cannot be
            // confirmed.
            let blindTarget = target == .claude || PasteTarget.isBrowser(app)
            var blindReturn = false
            var browserBox: Composer?   // a chat website's message box, which gets the keyboard before the paste
            var unreadBox: Composer?    // Claude's, when it could not be read before the paste: looked at once more after it
            if thenSend {
                let composer = Composer(pid: app.processIdentifier, windowID: windowID)
                let inBrowser = PasteTarget.isBrowser(app)
                if inBrowser { browserBox = composer }
                let lookStarted = Date()
                var before = await Task.detached { () -> ComposerState in
                    // Claude's box is often unreadable only for the first look: a second more and a half-written
                    // message in it is seen, and not sent. (A browser's page has been waited for already.)
                    let deadline = Date().addingTimeInterval(!blindTarget ? 3 : inBrowser ? 0 : 1)
                    var s = composer.read()
                    while s.text == nil, Date() < deadline {
                        try? await Task.sleep(for: .milliseconds(250))
                        s = composer.read()
                    }
                    return s
                }.value
                let slowLook = Date().timeIntervalSince(lookStarted) > 0.6
                var ours = self.pendingSends[windowID]   // an earlier auto-send still waiting in this window
                var waitedForOurs = false
                if let pending = ours, before.typed == "", Date().timeIntervalSince(pending.pastedAt) < 1.5 {
                    // Our own screenshot before this one may still be settling into the box (its send pauses while
                    // this paste runs): give it the same 1.5 s that send would have, and take that in, so this one
                    // can join it.
                    waitedForOurs = true
                    try? await Task.sleep(for: .milliseconds(Int((1.5 - Date().timeIntervalSince(pending.pastedAt)) * 1000)))
                    let settled = await Task.detached { composer.read() }.value
                    // Not if something may have been dropped in since this screenshot came (a drag that was not
                    // taking a screenshot).
                    if settled.typed == "", self.pendingSends[windowID]?.token == pending.token, !self.droppedSomething(since: max(armed.at, clickedAt)) {
                        self.pendingSends[windowID]?.images = max(pending.images, settled.images)
                        self.pendingSends[windowID]?.extras = max(pending.extras, settled.extras)
                    }
                    ours = self.pendingSends[windowID]
                    before = settled
                }
                lookRelocations = composer.relocations
                // Chrome reports a website's placeholder as the box's text. With no Send button (grok.com shows one
                // only while the box holds something) and no answer running, the box is empty: that text is its
                // placeholder, and counts as empty here and after the paste.
                if PasteTarget.isBrowser(app), let t = before.typed, !t.isEmpty, before.sendButton == nil, !before.streaming {
                    composer.learnEmpty(t)
                    before = await Task.detached { composer.read() }.value
                    SpeedyShared.log.notice("browser: the empty box reads its placeholder (\(t.count) characters); taken as empty")
                }
                if blindTarget {
                    // Paste and Return: only text seen in the box (where it can be read at all) holds it back.
                    if let typed = before.typed, !typed.isEmpty {
                        notSentWhy = "draft"
                    } else if self.droppedSomething(since: max(armed.at, lookStarted.addingTimeInterval(-1), clickedAt)) {
                        notSentWhy = "dropped"
                    } else if self.leftUnsent.contains(windowID), before.sendEnabled == true {
                        notSentWhy = "gathering"   // pictures pasted there earlier are still waiting for the tech
                    } else {
                        blindReturn = true
                        if before.text == nil, !inBrowser { unreadBox = composer }
                    }
                } else if let why = Self.sendBlocker(before, ours: ours.map { ($0.images, $0.extras) }) {
                    notSentWhy = why
                } else if self.droppedSomething(since: max(armed.at, lookStarted.addingTimeInterval(-1), clickedAt)) {
                    notSentWhy = "dropped"   // a drag just ended: what it dropped may not show in the box yet
                } else {
                    sendPlan = composer
                }
                SpeedyShared.log.notice("auto-send: before the paste: \(blindReturn ? "paste and Return (\(name))" : sendPlan != nil ? (ours != nil ? "joining the pending send" : "box clear") : notSentWhy, privacy: .public), box \(before.text == nil ? "unreadable" : "read"), streaming=\(before.streaming), pictures=\(before.images), extras=\(before.extras), composer=[\(before.buttons.joined(separator: ", "), privacy: .public)]")
                // A slow look (the tree was still waking) or the wait for our own screenshot: the tech must still be
                // where the screenshot was taken, and (unless a key was just pressed for this) not have started
                // anything since the quiet moment above.
                if (slowLook || waitedForOurs) && returnTo != nil {
                    if !self.stillThere(returnTo) || Self.input(since: quietSince) {
                        leaveReady("the tech moved on while the chat app was being read", toast: ready)
                        return
                    }
                }
            }
            if !stillWanted() { leaveReady("switched off", toast: nil); return }
            if self.state.workingInSession { leaveReady("text is being typed into the session", toast: ready); return }

            // While this paste has the chat app in front, a screenshot still counts as taken in the session (the
            // tech's next one may land before the paste is done).
            if let returnTo {
                self.recentAutoPaste = (returnTo, app.processIdentifier, Date().addingTimeInterval(5))
            }

            // A chat website: the keyboard may be on a link, a button or the address bar; it goes into the message
            // box first (where it is already, nothing changes).
            if PasteTarget.isBrowser(app), target != nil {
                let box = browserBox ?? Composer(pid: app.processIdentifier, windowID: windowID)
                let took = await Task.detached { box.focusBox() }.value
                if !took { SpeedyShared.log.notice("browser: the message box could not be given the keyboard") }
            }

            // Only the current ChatGPT app is known to route a paste to its message box from anywhere in the
            // window; its search and rename fields are the places a picture must not go.
            let pasteBegan = Date()
            let result = await Paster.paste(
                into: app, window: window, expectedChangeCount: expected,
                refuseOtherTextFields: target?.refusesOtherTextFields(in: app) ?? false,
                stillOnTarget: {
                    // From a session: no key, click or drag since the quiet moment (it would have gone into the chat
                    // app). By hover: the pointer still on the window.
                    !self.state.workingInSession && (returnTo == nil || !Self.input(since: quietSince))
                        && (!pointerMustStay || WindowHitTest.windowUnder()?.windowID == window.windowID)
                })
            SpeedyShared.log.notice("paste result: \(String(describing: result), privacy: .public)")
            // Nothing went in: the chat app is not in front for us any more (a clipboard change is the tech's next
            // screenshot landing, which still needs to count as taken in the session).
            if returnTo != nil, result != .pasted, result != .clipboardChanged, self.recentAutoPaste?.chatPID == app.processIdentifier {
                self.recentAutoPaste = nil
            }

            if let borrowToken {
                // Give ChatGPT a moment to read the picture before the old contents go back; straight away
                // when nothing was pasted.
                let delay: Duration = result == .pasted ? .milliseconds(1200) : .zero
                Task { @MainActor in
                    try? await Task.sleep(for: delay)
                    self.returnBorrowedClipboard(token: borrowToken)
                }
            }

            // A paste by hand (hover, click, shortcut, multi-capture), or one that is not to be sent, into this window:
            // whatever auto-send was waiting there stands down and the tech sends it all themselves.
            let earlierWaiting = self.pendingSends[windowID] != nil
            if result == .pasted, !thenSend || sendPlan == nil { self.pendingSends[windowID] = nil }
            if result == .pasted {
                if blindReturn || sendPlan != nil { self.leftUnsent.remove(windowID) } else { self.leftUnsent.insert(windowID) }
            }

            // A newer screenshot arrived while this one was being pasted: it is the one that is armed now. When that
            // one is a session screenshot waiting to be pasted and sent too, this one still becomes a waiting send,
            // and the newer paste joins it (both go in one message) instead of leaving both unsent.
            let superseded = self.armed?.id != armed.id
            let joinedByNext = superseded && result == .pasted && thenSend && sendPlan != nil
                && self.deferredAutoSend.map { $0.armedID == self.armed?.id && !$0.multi } == true
            if joinedByNext { SpeedyShared.log.notice("auto-send: a newer session screenshot came in; it will join this send") }
            guard !superseded || joinedByNext else {
                if result == .pasted, thenSend, blindReturn, self.deferredAutoSend != nil {
                    // Claude: the next screenshot's Return sends this one with it (it sends the whole box).
                } else if result == .pasted, thenSend {
                    self.pendingSends[windowID] = nil
                    Toast.show(withNote("Screenshot pasted into \(name), not sent: another one came in. Send them from \(name)"), seconds: 3.5)
                } else if result == .clipboardChanged, thenSend {
                    Toast.show("That screenshot was replaced on the clipboard before it could be pasted", seconds: 2.5)
                }
                // Unless a paste of ours follows straight away, the session comes back to the front.
                if self.deferredAutoSend == nil, self.deferredKeyPaste == nil { self.giveSessionBack(returnTo, from: app, window: returnWindow) }
                if self.armed != nil { self.dwellTicks = 0; self.startHoverTimer() }
                self.donePasting(generation)
                return
            }
            let fromFile = { if case .file = armed.ref { return true } else { return false } }()
            switch result {
            case .pasted where thenSend:
                if !superseded { self.disarm("pasted") }   // never the newer screenshot, which is still to go
                if blindReturn {
                    // Claude, or a chat website: give the picture a moment to attach, then press Return, as long as
                    // the chat app is still in front and the tech has not pressed a key or clicked since the paste
                    // began (that would be theirs, and keys pressed while it came forward went into its box).
                    try? await Task.sleep(for: .milliseconds(700))
                    // In a browser, Return must go to a message box: on a focused link or button it would click it.
                    // And where the box can be read, nothing may have been typed into it: keys pressed while the
                    // browser was coming forward land there.
                    var keyboardInBox = true
                    if PasteTarget.isBrowser(app) {
                        keyboardInBox = Paster.focusedElementRole(pid: app.processIdentifier) == "AXTextArea"
                        if keyboardInBox, let box = browserBox {
                            let typed = await Task.detached { box.read().typed }.value
                            SpeedyShared.log.notice("auto-send: after the paste the \(name, privacy: .public) box holds \(typed.map { "\($0.count) typed" } ?? "unreadable", privacy: .public)")
                            if let typed, !typed.isEmpty { keyboardInBox = false }
                        }
                    } else if let box = unreadBox, let typed = await Task.detached(operation: { box.read().typed }).value, !typed.isEmpty {
                        SpeedyShared.log.notice("auto-send: \(name, privacy: .public)'s box can be read now and holds typed text; not sent")
                        keyboardInBox = false
                    }
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier, keyboardInBox,
                       !Self.input(since: pasteBegan), !TextTyper.physicalModifiersDown(), stillWanted() {
                        Paster.postReturn()
                        SpeedyShared.log.notice("auto-send: Return pressed in \(name, privacy: .public) (its message box cannot be read)")
                        Toast.show(withNote("Screenshot sent to \(name)"), seconds: clipboardReplaced ? 3 : 1.4)
                        if keyPressedAt == nil, asked == nil { self.recentSessionSend = (Date(), -1, true) }
                    } else {
                        SpeedyShared.log.notice("auto-send: \(name, privacy: .public) left in the paste (the tech was busy, or it was switched off)")
                        Toast.show(withNote("Screenshot pasted into \(name), not sent. Press Return in \(name) to send it"), seconds: 3.5)
                    }
                    if let returnTo, !returnTo.isTerminated {
                        handBack(returnTo)
                        self.recentAutoPaste = (returnTo, app.processIdentifier, Date().addingTimeInterval(1))
                    }
                    break
                }
                guard let composer = sendPlan else {
                    // Left in the chat app for the tech to finish: no jump back, no send.
                    Toast.show(withNote(earlierWaiting ? "Screenshot pasted into \(name), not sent, with the one before it. Send them from \(name)"
                               : notSentWhy == "draft" ? "Screenshot pasted into \(name). There is already a message in progress, so it was not sent"
                               : notSentWhy == "gathering" ? "Screenshot pasted into \(name) with the ones already there, not sent. Send them from \(name)"
                               : notSentWhy == "dropped" ? "Screenshot pasted into \(name), not sent: something may have been dropped into the message box"
                               : "Screenshot pasted into \(name), not sent. Send it from \(name)"), seconds: 4)
                    self.giveSessionBack(returnTo, from: app, window: returnWindow)
                    break
                }
                // An earlier auto-send waiting in this window stands down now; this one takes it all.
                let token = self.nextSendToken
                self.nextSendToken += 1
                let pastedAt = Date()
                if keyPressedAt == nil, asked == nil { self.recentSessionSend = (pastedAt, token, false) }
                self.pendingSends[windowID] = PendingSend(token: token, images: self.pendingSends[windowID]?.images ?? 0,
                                                          extras: self.pendingSends[windowID]?.extras ?? 0, pastedAt: pastedAt)
                if let returnTo {
                    self.recentAutoPaste = (returnTo, app.processIdentifier, Date().addingTimeInterval(3))
                }
                try? await Task.sleep(for: .milliseconds(350))
                // The box must still hold nothing typed: keys the tech typed while the chat app was coming forward
                // land in its box, and those are not to be sent.
                let after = await Task.detached { () -> ComposerState in
                    var s = composer.read()
                    var tries = 0
                    while s.text == nil, tries < 6 {
                        try? await Task.sleep(for: .milliseconds(150))
                        tries += 1
                        s = composer.read()
                    }
                    return s
                }.value
                guard after.typed == "" else {
                    if self.pendingSends[windowID]?.token == token { self.pendingSends[windowID] = nil }
                    SpeedyShared.log.notice("auto-send: after the paste the box holds \(after.typed == nil ? "something unreadable" : "typing", privacy: .public); not sent")
                    Toast.show(withNote(after.typed == nil ? "Screenshot pasted into \(name), not sent. Send it from \(name)"
                                                           : "Screenshot pasted into \(name), not sent: some typing went into the message box"), seconds: 4)
                    // The tech was working in the session: their next keys belong there, not in the chat app.
                    if let returnTo, !returnTo.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                        handBack(returnTo)
                    }
                    break
                }
                guard self.pendingSends[windowID]?.token == token else { break }   // a newer paste took over
                guard composer.relocations == lookRelocations else {
                    // The message box was replaced between the look and the paste (another conversation): not sent.
                    self.pendingSends[windowID] = nil
                    SpeedyShared.log.notice("auto-send: the message box changed before the paste; not sent")
                    Toast.show(withNote("Screenshot pasted into \(name), not sent: the conversation changed. Send it from \(name)"), seconds: 4)
                    if let returnTo, !returnTo.isTerminated { handBack(returnTo) }
                    break
                }
                self.pendingSends[windowID]?.images = after.images
                self.pendingSends[windowID]?.extras = after.extras
                // Back to the session (the send needs no focus): any key or click in the moment the chat app was in
                // front was meant for the session.
                var handoff = pastedAt
                var handedBack = false
                if let returnTo, !returnTo.isTerminated {
                    handBack(returnTo)
                    handoff = Date()
                    handedBack = true
                    self.recentAutoPaste = (returnTo, app.processIdentifier, Date().addingTimeInterval(1))
                }
                self.donePasting(generation)
                _ = await self.send(in: app, window: windowID, composer: composer, baselineImages: after.images,
                                    baselineExtras: after.extras, relocations: composer.relocations, handoff: handoff,
                                    handedBack: handedBack, returnTo: returnTo, token: token, byKey: keyPressedAt != nil,
                                    clipboardNote: clipboardReplaced)
            case .pasted:
                self.disarm("pasted")
                if let returnTo {
                    // Multi-capture: give the LLM a moment to take the picture, then back to the session.
                    try? await Task.sleep(for: .milliseconds(350))
                    handBack(returnTo)
                    Toast.show("Added to the message in \(name). Send it when you have them all", seconds: 2)
                } else if earlierWaiting {
                    Toast.show("Screenshot pasted into \(name). The one before it was not sent either; send them from \(name)", seconds: 4)
                } else {
                    Toast.show(clipboardReplaced ? "Screenshot pasted into \(name). It is now on your clipboard too"
                                                 : "Screenshot pasted into \(name)", seconds: clipboardReplaced ? 3 : 1.4)
                }
            case .notTrusted:
                self.disarm("no accessibility")
                Toast.show("Speedy Bot needs Accessibility permission to paste", seconds: 3)
                self.state.showWindow?()
            case .clipboardChanged:
                self.disarm("clipboard changed")
                if thenSend, let returnTo {
                    // Usually the tech's next screenshot, which is pasted next; if nothing of ours follows, the session
                    // comes back to the front.
                    Toast.show("That screenshot was replaced on the clipboard before it could be pasted", seconds: 2.5)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        MainActor.assumeIsolated {
                            if !self.pasting, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                                handBack(returnTo)
                            }
                        }
                    }
                }
            case .otherFieldFocused where returnTo != nil:
                // From a session: the tech is not in the chat app to click its message box. Ready for a move there.
                self.giveSessionBack(returnTo, from: app, window: returnWindow)
                Toast.show("Screenshot not pasted: \(name) had another field selected. Move to \(name) to paste it", seconds: 3)
                self.sawPointerElsewhere = false
                self.dwellTicks = 0
                self.startHoverTimer()
            case .pointerLeft where returnTo != nil:
                // The tech typed or clicked just before the paste keystroke: nothing went in, the session comes back.
                self.giveSessionBack(returnTo, from: app, window: returnWindow)
                Toast.show(ready, seconds: 2.5)
                self.sawPointerElsewhere = false
                self.dwellTicks = 0
                self.startHoverTimer()
            case .otherFieldFocused:
                if fromFile {
                    // The file is still there: stay armed, so clicking the message box and trying again works.
                    Toast.show("Click the message box first, then try again", seconds: 3.5)
                    self.sawPointerElsewhere = false
                    self.dwellTicks = 0
                    self.startHoverTimer()
                } else {
                    self.disarm("other field focused")
                    Toast.show("Screenshot is on the clipboard. Click the message box and press ⌘V", seconds: 3.5)
                }
            case .pointerLeft:
                // The pointer has been elsewhere again; pasting waits for it to come back.
                self.sawPointerElsewhere = true
                self.dwellTicks = 0
                self.startHoverTimer()
            case .modifiersHeld, .activationTimedOut:
                // Nothing went in. A paste from the session gives the session back, and says so.
                if let returnTo {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { handBack(returnTo) }
                    Toast.show(result == .modifiersHeld ? "Screenshot not pasted: a key was held down. Move to \(name) to paste it"
                                                        : "Screenshot not pasted: \(name) did not come forward. Move to \(name) to paste it", seconds: 3)
                }
                // Stay armed: let the tech move away and come back to try again.
                self.sawPointerElsewhere = false
                self.dwellTicks = 0
                self.startHoverTimer()
            }
            self.donePasting(generation)
        }
    }
}
