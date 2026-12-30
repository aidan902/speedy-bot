import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Which window of the session app had keyboard focus when the shortcut was pressed, checkable from the
/// typing thread. ScreenConnect pops its Chat window to the front when the customer sends a message; typing
/// must stop the moment that happens, or the rest of the clipboard (and its Return) goes to the customer.
struct FocusProbe: @unchecked Sendable {
    let pid: pid_t
    let window: AXUIElement?

    /// `answered` is false when the app did not reply (busy, timed out): that is "unknown", not "changed".
    private static func focusedWindow(_ pid: pid_t) -> (answered: Bool, window: AXUIElement?) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var v: AnyObject?
        let err = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &v)
        guard err == .success, let v, CFGetTypeID(v) == AXUIElementGetTypeID() else {
            return (err == .noValue, nil)   // .noValue is a real answer: the app has no focused window
        }
        return (true, (v as! AXUIElement))
    }

    private static func title(_ window: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(window, 0.25)
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &v) == .success ? v as? String : nil
    }

    static func isChatOrStatus(_ title: String?) -> Bool {
        guard let title else { return false }
        return title.hasPrefix("Chat - ") || title.hasPrefix("Status - ")
    }

    static func capture(pid: pid_t) -> (probe: FocusProbe, title: String?) {
        let w = focusedWindow(pid).window
        return (FocusProbe(pid: pid, window: w), w.flatMap(title))
    }

    /// False once keyboard focus is known to have moved to another window of the app.
    func stillFocused() -> Bool {
        let now = Self.focusedWindow(pid)
        guard now.answered else { return true }
        guard let window else {
            // The app gave no window at the start, so there is nothing to compare; still never type into chat.
            return !Self.isChatOrStatus(now.window.flatMap(Self.title))
        }
        guard let current = now.window else { return false }
        return CFEqual(current, window)
    }
}

/// Feature B: Cmd+Shift+V while a ScreenConnect session is in front TYPES the clipboard text into the remote
/// machine, key by key. Esc stops it. The shortcut is only claimed while ScreenConnect is frontmost, so
/// Cmd+Shift+V keeps its normal meaning everywhere else.
@MainActor
final class RemoteTypingController {
    private unowned let state: AppState
    private var gate: FrontmostAppGate?
    /// Computer paste: ⌘V, claimed only while a ScreenConnect session app is in front and the choice is on.
    private var pasteGate: FrontmostAppGate?
    private var computerPaste = false
    /// ⌃Space (or the tech's own): the keypad's Password key from the keyboard, claimed only while a session is in front.
    private var passwordGate: FrontmostAppGate?
    private var passwordSpec: HotKeySpec?
    /// The shortcut was pressed; the search opens once its keys are up.
    private var waitingForPasswordKeys = false
    private var hotKeyCode = CGKeyCode(kVK_ANSI_V)
    private var hotKeyModifiers = cmdKey | shiftKey
    private var escKey: GlobalHotKey?
    /// Return and Enter while something is being typed: let through, they would send or run the half typed so far.
    /// They are kept, and Return is pressed once the text is all there.
    private var returnKeys: [GlobalHotKey] = []
    private var returnWanted = false
    /// The text being typed is a 1Password pick that asked for Enter after it.
    private var enterAfter = false
    /// The last typing that ended well: a Return pressed in its last instant, already taken from the remote, still goes out.
    private var justTyped: (focus: FocusProbe, at: Date)?
    private var observers: [NSObjectProtocol] = []
    private var enabled = false
    /// The Password key: Speedy Bot is not Off and typing is on. Unlike `enabled`, no session has to be open (it
    /// also types on .fm sites on this Mac).
    private var passwordEnabled = false
    /// A 1Password pick for a page on this Mac is being fetched or typed: a session closing does not stop it.
    private var localRun = false

    private var typing = false
    private var targetPID: pid_t = 0
    private let cancelled = AtomicFlag()
    private let sessionInFront = AtomicFlag()
    /// A long clipboard needs the shortcut twice; this remembers the first press.
    private var pendingConfirm: (changeCount: Int, until: Date)?

    /// Above this many characters the shortcut has to be pressed twice (ScreenConnect's own warning is at 200).
    private let confirmAbove = 500

    init(state: AppState) { self.state = state }

    func setEnabled(_ on: Bool) {
        enabled = on
        if on {
            if gate == nil { build() }
            gate?.enabled = true
            passwordGate?.enabled = true
            pasteGate?.enabled = true
        } else {
            gate?.enabled = false
            passwordGate?.enabled = false
            pasteGate?.enabled = false
            if !(localRun && passwordEnabled) { cancelled.set(true) }
            pendingConfirm = nil
        }
    }

    func setPasswordEnabled(_ on: Bool) {
        passwordEnabled = on
        if on {
            if gate == nil { build() }   // Esc and the front-app watch; the session shortcuts still follow `enabled`
        } else {
            cancelled.set(true)          // Off, or typing switched off: nothing more is typed anywhere
            picker.close()
        }
    }

    private func build() {
        registerHotKey()
        escKey = GlobalHotKey(keyCode: kVK_Escape, carbonModifiers: 0) { [weak self] in self?.cancelled.set(true) }
        returnKeys = [kVK_Return, kVK_ANSI_KeypadEnter].map { GlobalHotKey(keyCode: $0, carbonModifiers: 0) { [weak self] in self?.returnPressed() } }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Only the very app the typing started in counts, not any ScreenConnect process.
                self.sessionInFront.set(NSWorkspace.shared.frontmostApplication?.processIdentifier == self.targetPID)
            }
        })
        // The V key moves when the tech switches keyboard layout; move the shortcut with it.
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.Carbon.TISNotifySelectedKeyboardInputSourceChanged"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.registerHotKey(); self?.registerPasswordHotKey(); self?.registerPasteHotKey() }
        })
        registerPasswordHotKey()
        registerPasteHotKey()
    }

    func setComputerPaste(_ on: Bool) {
        guard on != computerPaste else { return }
        computerPaste = on
        if gate == nil, on { build() }
        registerPasteHotKey()
    }

    /// (Re)creates ⌘V for Computer paste, on the key that means V with ⌘ on this layout; none while it is off.
    private func registerPasteHotKey() {
        pasteGate?.stop()
        pasteGate = nil
        guard computerPaste else { return }
        let code = Int(LayoutKeyMap.keyCodeWithCommand(for: "v") ?? CGKeyCode(kVK_ANSI_V))
        let spec = HotKeySpec(keyCode: code, carbonModifiers: cmdKey)
        if let job = state.owner(of: spec, except: .typing) {
            SpeedyShared.log.notice("computer paste: ⌘V not claimed, it is the shortcut for \(job, privacy: .public)")
            return
        }
        let hk = GlobalHotKey(keyCode: code, carbonModifiers: cmdKey) { [weak self] in self?.computerPastePressed() }
        // Only held where it can do its job: the session app itself (not a ScreenConnect web page kept as an app,
        // where ⌘V must paste), with the permissions typing needs (without them ⌘V would only show an error), and
        // not while the 1Password search is up (⌘V there pastes into the search box).
        let g = FrontmostAppGate(hotKey: hk, matches: { [weak self] app in
            SessionPointer.isSessionApp(app) && Permissions.accessibilityTrusted && Permissions.canPostEvents
                && self?.searchOpen != true
        })
        g.enabled = enabled
        pasteGate = g
    }

    /// The 1Password search panel is up (or has closed): ⌘V is let go of while it is, and claimed again after.
    private(set) var searchOpen = false
    func setSearchOpen(_ open: Bool) {
        searchOpen = open
        resyncShortcuts()
    }

    /// ⌘V in the session window types this Mac's clipboard. ScreenConnect has already passed ⌘ to the remote (the
    /// Windows key there): a Control tap now, while ⌘ is down, makes it no bare Windows-key press, or Start would
    /// open and take the typing. In ScreenConnect's own Chat or Status window ⌘V is an ordinary paste.
    private func computerPastePressed() {
        guard enabled, computerPaste, let front = NSWorkspace.shared.frontmostApplication, SessionPointer.isSessionApp(front) else { return }
        let pid = front.processIdentifier
        let v = CGKeyCode(LayoutKeyMap.keyCodeWithCommand(for: "v") ?? CGKeyCode(kVK_ANSI_V))
        let source = CGEventSource(stateID: .privateState)
        func post(_ key: CGKeyCode, down: Bool, flags: CGEventFlags, type: CGEventType? = nil, to target: pid_t) {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { return }
            if let type { e.type = type }
            e.flags = flags
            e.postToPid(target)
        }
        // Spotlight, Raycast, Alfred and the like open over the session without becoming the app in front: when one
        // of them has the keyboard, ⌘V is an ordinary paste into it (sent straight there, past this hot key).
        if let owner = SessionPointer.keyboardOwner(), owner != pid {
            post(v, down: true, flags: .maskCommand, to: owner)
            post(v, down: false, flags: .maskCommand, to: owner)
            return
        }
        if FocusProbe.isChatOrStatus(FocusProbe.capture(pid: pid).title) {
            post(v, down: true, flags: .maskCommand, to: pid)
            post(v, down: false, flags: .maskCommand, to: pid)
            return
        }
        post(CGKeyCode(kVK_Control), down: true, flags: [.maskCommand, .maskControl], type: .flagsChanged, to: pid)
        post(CGKeyCode(kVK_Control), down: false, flags: .maskCommand, type: .flagsChanged, to: pid)
        SpeedyShared.log.notice("computer paste: ⌘V in the session")
        fire(releaseKey: UInt16(v), label: "⌘V")
    }

    /// (Re)creates the Password shortcut: the tech's own, or ⌃Space. Not claimed
    /// at all when another of Speedy Bot's jobs already has that combination (a shortcut recorded before this one
    /// existed).
    private func registerPasswordHotKey() {
        let spec = state.passwordShortcut ?? HotKeySpec.defaultPassword
        if passwordGate != nil, spec == passwordSpec { return }
        passwordGate?.stop()
        passwordGate = nil
        passwordSpec = spec
        if let job = state.owner(of: spec, except: .password) {
            SpeedyShared.log.notice("password shortcut \(spec.label, privacy: .public) not claimed: it is the shortcut for \(job, privacy: .public)")
            return
        }
        let hk = GlobalHotKey(keyCode: spec.keyCode, carbonModifiers: spec.carbonModifiers) { [weak self] in self?.passwordFromShortcut() }
        let g = FrontmostAppGate(hotKey: hk, matches: FrontmostAppGate.isScreenConnect)
        g.enabled = enabled
        passwordGate = g
    }

    /// The Password shortcut. ScreenConnect has already passed its modifiers to the remote (⌃ as Ctrl, ⌘ as the
    /// Windows key, ⇧ as Shift). The search would take the keyboard, so their key-ups would never reach the remote and
    /// Windows would keep them held: the next keys typed there would be Ctrl or Windows-key shortcuts. So the search
    /// opens only once every key of the shortcut is up and the session has passed that on.
    /// Brings both shortcuts in line with the app in front again (a missed or misread app switch is caught up with).
    func resyncShortcuts() {
        gate?.sync()
        passwordGate?.sync()
        pasteGate?.sync()
    }

    private func passwordFromShortcut() {
        SpeedyShared.log.notice("password shortcut pressed\(self.busyReason.map { "; ignored: \($0)" } ?? "", privacy: .public)")
        guard enabled, !typing, !pickInFlight, !openingPicker, !waitingForPasswordKeys else { return }
        waitingForPasswordKeys = true
        let key = CGKeyCode(passwordSpec?.keyCode ?? Int(kVK_Space))
        let label = state.passwordShortcutLabel
        DispatchQueue.global(qos: .userInitiated).async {
            let wait = TextTyper.waitForPhysicalRelease(key: key, timeout: 3.0)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.waitingForPasswordKeys = false
                    guard wait.released else { Toast.show("Let go of the keys, then press \(label) again", seconds: 3); return }
                    self.passwordFromKey()
                }
            }
        }
    }

    /// (Re)creates the shortcut: the tech's own if they recorded one, otherwise Cmd+Shift+V on the key that
    /// means V while Command is held on the current layout.
    private func registerHotKey() {
        let custom = state.typingShortcut
        let code = custom.map { CGKeyCode($0.keyCode) } ?? LayoutKeyMap.keyCodeWithCommand(for: "v") ?? CGKeyCode(kVK_ANSI_V)
        let mods = custom?.carbonModifiers ?? (cmdKey | shiftKey)
        if gate != nil, code == hotKeyCode, mods == hotKeyModifiers { return }
        gate?.stop()
        hotKeyCode = code
        hotKeyModifiers = mods
        let hk = GlobalHotKey(keyCode: Int(code), carbonModifiers: mods) { [weak self] in self?.fire() }
        let g = FrontmostAppGate(hotKey: hk, matches: FrontmostAppGate.isScreenConnect)
        g.enabled = enabled
        gate = g
    }

    /// The tech recorded a different shortcut (or went back to the standard one).
    func shortcutChanged() {
        if gate != nil { registerHotKey(); registerPasswordHotKey() }
    }

    // MARK: the shortcut

    /// The keypad's Type key: the same as the shortcut, so a ScreenConnect session has to be in front.
    func typeFromKey() {
        guard enabled else { Toast.show("Typing into ScreenConnect is switched off in Speedy Bot", seconds: 2.5); return }
        guard let front = NSWorkspace.shared.frontmostApplication, FrontmostAppGate.isScreenConnect(front) else {
            Toast.show("Click into the ScreenConnect session first, then press Type", seconds: 2.5)
            return
        }
        fire()
    }

    /// ⌘V over a session (Mac shortcuts in ScreenConnect sessions): types this Mac's clipboard, as the typing
    /// shortcut does. The V is let go before anything is typed.
    func typeFromCommandV() {
        guard enabled else { return }
        fire(releaseKey: SessionShortcutsController.letters().v, label: "⌘V")
    }

    /// `releaseKey` / `label`: the key that started it and its name, when that is not the typing shortcut (⌘V).
    private func fire(releaseKey: UInt16? = nil, label: String? = nil) {
        let shortcut = label ?? state.typingShortcutLabel
        guard !typing else { return }
        // The 1Password search can hold the keyboard while the session stays the app in front: the clipboard would be
        // typed into the search (and a line break in it could pick a login), and no front-app check here can see that.
        guard !picker.isOpen else {
            Toast.show("Close the 1Password search first (Esc), then press \(shortcut) again", seconds: 3)
            return
        }
        guard let front = NSWorkspace.shared.frontmostApplication, FrontmostAppGate.isScreenConnect(front) else { return }
        guard Permissions.accessibilityTrusted, Permissions.canPostEvents else {
            Toast.show("Speedy Bot needs Accessibility permission to type", seconds: 3)
            state.showWindow?()
            return
        }
        let pb = NSPasteboard.general
        guard let raw = pb.string(forType: .string), !raw.isEmpty else {
            Toast.show(PasteboardWatcher.looksLikeScreenshot(pb)
                       ? "The clipboard holds a screenshot, not text. Copy the text again" : "Clipboard has no text to type", seconds: 3)
            return
        }
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        // A trailing line break would press Return for the tech (submitting a password or running a command).
        while text.hasSuffix("\n") { text.removeLast() }
        guard !text.isEmpty else { Toast.show("Clipboard has no text to type"); return }

        // ScreenConnect's own Chat and Status windows belong to the same app. Typing a password into chat
        // and pressing Return would send it to the customer.
        let focus = FocusProbe.capture(pid: front.processIdentifier)
        if FocusProbe.isChatOrStatus(focus.title) {
            Toast.show("That is the ScreenConnect chat window. Click the remote screen first", seconds: 3)
            return
        }
        if TextTyper.capsLockOn {
            Toast.show("Caps Lock is on. Turn it off and press \(shortcut) again", seconds: 3)
            return
        }
        guard let (plan, options) = typingPlan(text) else { return }
        guard !plan.keys.isEmpty else { Toast.show("Clipboard has no text to type"); return }

        if text.count > confirmAbove {
            if let p = pendingConfirm, p.changeCount == pb.changeCount, Date() < p.until {
                pendingConfirm = nil
            } else {
                pendingConfirm = (pb.changeCount, Date().addingTimeInterval(5))
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
                Toast.show("Press \(shortcut) again to type \(text.count) characters (\(lines) line\(lines == 1 ? "" : "s"))", seconds: 4)
                return
            }
        }
        if let releaseKey {
            cancelled.set(false)   // start() leaves that to whoever passes a key of their own
            start(plan: plan, options: options, focus: focus.probe, releaseKey: CGKeyCode(releaseKey), retry: shortcut)
        } else {
            start(plan: plan, options: options, focus: focus.probe)
        }
    }

    /// The keys for `text` on this Mac's layout, or nil (with a note) when the layout cannot be read or cannot type
    /// every character: all or nothing, since a password with one character missing is a wrong password, and a
    /// command with a character missing is a different command.
    /// `secret`: a password from 1Password. Typed exactly (no curly quote or dash turned into a plain one), and the
    /// characters that cannot be typed are never shown.
    private func typingPlan(_ text: String, secret: Bool = false) -> (TypingPlan, TypingOptions)? {
        guard let keyMap = LayoutKeyMap.current() else {
            Toast.show("Could not read this Mac's keyboard layout")
            return nil
        }
        var options = state.fastTyping ? TypingOptions.fast : TypingOptions()
        if secret { options.asciiFold = false }
        // Copied text with several lines goes in whole: Enter at the first line break would send a message halfway
        // through. A sign-in's own Enter (after the password) is a real one.
        options.softLineBreaks = !secret
        let text = secret ? text : Self.tabsAsSpaces(text)
        let plan = TextTyper.plan(text, keyMap: keyMap, options: options)
        guard plan.skipped.isEmpty else {
            var seen = Set<Character>()
            let sample = String(plan.skipped.filter { seen.insert($0).inserted }.prefix(8))
            Toast.show(secret ? "This password has characters this keyboard layout cannot type. Nothing was typed"
                              : "This keyboard cannot type: \(sample)  Nothing was typed", seconds: 4)
            SpeedyShared.log.notice("typing refused: characters not on this keyboard layout")
            return nil
        }
        return (plan, options)
    }

    /// Tabs in copied text: a Tab key moves the keyboard on, in a web mail or a ticket often to the Send button, which
    /// the next space then presses. So text with several lines, or that begins with a tab, gets spaces. One line keeps
    /// its Tab key: "user<tab>password" fills in two boxes.
    nonisolated static func tabsAsSpaces(_ text: String) -> String {
        guard text.contains("\n") || text.hasPrefix("\t") else { return text }
        return text.replacingOccurrences(of: "\t", with: "    ")
    }

    /// Text is being typed, or a login is on its way into the session: nothing else may take the front now.
    var isWorking: Bool { typing || pickInFlight }

    // MARK: 1Password

    private lazy var picker: PasswordPicker = {
        let picker = PasswordPicker()
        // The search holds the keyboard while the session stays in front: ⌘Space and ⌘Tab are left alone meanwhile.
        picker.onOpenChange = { [weak self] open in self?.state.passwordSearchChanged(open: open) }
        picker.onSetUp = { [weak self] in self?.state.showOnePasswordSetup?() }
        return picker
    }()
    /// A pick is being fetched and the session brought back: Esc (or switching Speedy Bot off) still stops it.
    private var pickInFlight = false
    /// What a "let go of the keys" note tells the tech to press again.
    private var retryLabel = ""

    /// Where a 1Password pick is typed: a ScreenConnect session window, or a page on a .fm site in a browser on this Mac.
    private struct PasswordTarget {
        let app: NSRunningApplication
        let window: WindowUnderPointer?
        let focus: FocusProbe
        /// "The ScreenConnect session" / "The browser", for the notes.
        let name: String
        /// On this Mac: the site the page was on when the key was pressed; nothing is typed once it is elsewhere.
        let pageHost: String?
        /// A session: its window read off the screen when the key was pressed (sites, or a Windows sign-in).
        var screen: Task<[SessionProbe.Line], Never>? = nil
        var windowID: CGWindowID? = nil
        /// A session: the machine's name, for remembering which login went with it.
        var machine: String? = nil
    }

    /// The keypad's Password key (or the menu): a search over the local 1Password vault, opened over the ScreenConnect
    /// session in front, or over a browser on this Mac showing a .fm site. Logins saved for the page's site come first
    /// (the remote browser's address is read off the session window, this Mac's through accessibility). The pick is
    /// typed into that window key by key, never through the clipboard. Pressed again while the search is up, it
    /// types the chosen login.
    /// Why a press of the Password key or shortcut is ignored right now, for the log; nil when it is not.
    private var busyReason: String? {
        if !enabled && !passwordEnabled { return "typing is switched off" }
        if typing { return "still typing the last one" }
        if pickInFlight { return "still fetching the last pick from 1Password" }
        if openingPicker { return "still reading the browser page" }
        if waitingForPasswordKeys { return "waiting for the last press's keys to be let go" }
        return nil
    }

    func passwordFromKey() {
        guard passwordEnabled else { Toast.show("Typing into ScreenConnect is switched off in Speedy Bot", seconds: 2.5); return }
        if let busy = busyReason {
            SpeedyShared.log.notice("Password ignored: \(busy, privacy: .public)")
            if typing { Toast.show("Still typing the last one. Press again when it is done", seconds: 2) }
            return
        }
        if picker.isOpen {
            if !picker.pickChosen() {
                Toast.show(picker.isWaiting ? "Wait for 1Password's list, then press Password again" : "Pick a login first, or type to search", seconds: 2)
            }
            return
        }
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        guard OnePassword.cliPath != nil else {
            // The steps open by themselves the first time only: someone without 1Password may press ⌃Space for the remote.
            if SpeedyShared.bool(SpeedyShared.onePasswordSetupShownKey, default: false) {
                Toast.show("1Password is not set up on this Mac. Speedy Bot's menu bar icon > Set Up 1Password…", seconds: 4)
            } else {
                SpeedyShared.defaults.set(true, forKey: SpeedyShared.onePasswordSetupShownKey)
                state.showOnePasswordSetup?()
                Toast.show("1Password is not set up on this Mac yet. Follow the steps, or come back to them from the menu bar icon > Set Up 1Password…", seconds: 5)
            }
            return
        }
        if FrontmostAppGate.isScreenConnect(front) {
            guard enabled else { Toast.show("Typing into ScreenConnect is switched off in Speedy Bot", seconds: 2.5); return }
            passwordForSession(front)
        } else if PasteTarget.isBrowser(front) {
            passwordForBrowser(front)
        } else {
            Toast.show("Click into a ScreenConnect session, or a .fm site in your browser, then press Password", seconds: 3)
        }
    }

    /// The browser page is read before the search opens (well under a second); a second press meanwhile is ignored.
    private var openingPicker = false

    /// AppKit's frame (bottom-left origin) of a window CG gave (top-left origin of the primary screen).
    private static func appKitFrame(_ w: WindowUnderPointer) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: w.bounds.minX, y: primaryHeight - w.bounds.maxY, width: w.bounds.width, height: w.bounds.height)
    }

    private func passwordForSession(_ front: NSRunningApplication) {
        let focus = FocusProbe.capture(pid: front.processIdentifier)
        if FocusProbe.isChatOrStatus(focus.title) {
            Toast.show("That is the ScreenConnect chat window. Click the remote screen first", seconds: 3)
            return
        }
        let window = WindowHitTest.frontWindow(ofPID: front.processIdentifier)
        SpeedyShared.log.notice("1Password: picker opened over the session")
        let windowID = window?.windowID
        // Read once, while 1Password lists: the sites a browser there shows, or else a Windows sign-in screen.
        let screen = Task<[SessionProbe.Line], Never> {
            guard let windowID else { return [] }
            return await SessionProbe.screenLines(windowID: windowID) ?? []
        }
        let machine = PickMemory.machine(fromTitle: focus.title ?? "")
        let target = PasswordTarget(app: front, window: window, focus: focus.probe, name: "The ScreenConnect session", pageHost: nil,
                                    screen: screen, windowID: windowID, machine: machine)
        picker.show(place: focus.title ?? "the session", session: focus.title ?? "", over: window.map(Self.appKitFrame), target: front,
                    preferred: machine.flatMap(PickMemory.recall(machine:)), reading: {
            let lines = await screen.value
            let prompt = WindowsPrompt.showing(in: lines)
            // With a Windows prompt up, a site behind it says nothing about which login is wanted.
            let hosts = prompt == nil ? OnePassword.pageHosts(in: lines) : []
            SpeedyShared.log.notice("1Password: remote page read as \(hosts.first ?? "no site", privacy: .private)")
            if let prompt { SpeedyShared.log.notice("1Password: Windows screen \(String(describing: prompt), privacy: .public)") }
            return PageReading(hosts: hosts, windowsNote: prompt?.note)
        }) { [weak self] item, kind, how in
            self?.typePick(item, kind: kind, how: how, target: target)
        }
    }

    /// On this Mac: only on a site with ".fm" in its name, and only into a field on the page (not the address bar).
    private func passwordForBrowser(_ front: NSRunningApplication) {
        let pid = front.processIdentifier
        openingPicker = true
        Task { @MainActor [weak self] in
            let page = await OnePassword.browserPage(pid: pid)
            guard let self else { return }
            self.openingPicker = false
            // The tech may have moved on while the page was read.
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, !self.picker.isOpen, !self.typing, !self.pickInFlight else { return }
            if page.inBrowserField {
                Toast.show("Click into the password field on the page first, then press Password", seconds: 3)
                return
            }
            guard let host = page.host else {
                Toast.show("Could not tell which page has the keyboard, so nothing was opened. Click into the password field and try again", seconds: 3.5)
                return
            }
            let title = WindowHitTest.frontWindow(ofPID: pid)?.title.lowercased() ?? ""
            if title.contains("screenconnect") || title.contains("connectwise control") {
                Toast.show("That is a ScreenConnect session in the browser. Use the ScreenConnect app for sessions", seconds: 3)
                return
            }
            guard OnePassword.typesLocally(onHost: host) else {
                Toast.show("On this Mac, Password types only on .fm sites (this is \(host))", seconds: 3)
                return
            }
            let focus = FocusProbe.capture(pid: pid)
            let window = WindowHitTest.frontWindow(ofPID: pid)
            SpeedyShared.log.notice("1Password: picker opened over a browser page on \(host, privacy: .public)")
            let target = PasswordTarget(app: front, window: window, focus: focus.probe, name: "The browser", pageHost: host)
            self.picker.show(place: "\(host) on this Mac", session: "", over: window.map(Self.appKitFrame), target: front,
                             reading: { PageReading(hosts: [host], windowsNote: nil) }) { [weak self] item, kind, how in
                // On this Mac the keyboard's place is read before typing (a field on the page), so ⇧ has nothing to add.
                self?.typePick(item, kind: kind, how: PickHow(byReturn: how.byReturn, onClick: false), target: target)
            }
        }
    }

    /// `how`: picked with Return (for "Press Enter when I pick with Return"), or with ⇧ (wait for a click in the session).
    private func typePick(_ item: OnePassword.Item, kind: PickKind, how: PickHow, target: PasswordTarget) {
        // From the pick on, Esc stops it (and is not passed on to the remote), as does switching Speedy Bot off.
        pickInFlight = true
        localRun = target.pageHost != nil
        if let machine = target.machine { PickMemory.remember(itemID: item.id, machine: machine) }
        PickMemory.rememberUse(itemID: item.id)
        cancelled.set(false)
        escKey?.register()
        let me = ProcessInfo.processInfo.processIdentifier
        let app = target.app, pid = target.app.processIdentifier
        Task { @MainActor in
            @MainActor func stop(_ note: String?) {
                self.pickInFlight = false
                self.localRun = false
                self.escKey?.unregister()
                self.resyncShortcuts()
                if let note { Toast.show(note, seconds: 3) }
            }
            // A session pick needs session typing on; a pick for this Mac only needs Speedy Bot on (not Off).
            @MainActor func stoppedByTech() -> Bool {
                self.cancelled.get() || !(target.pageHost == nil ? self.enabled : self.passwordEnabled)
            }
            let secrets: OnePassword.Secrets
            do {
                secrets = try await OnePassword.secrets(of: item.id)
            } catch let failure as OnePassword.Failure {
                stop(failure.message)
                return
            } catch {
                stop("1Password could not be read")
                return
            }
            let password = secrets.password
            if stoppedByTech() { stop("Stopped. Nothing was typed"); return }
            guard kind == .userOnly || !password.isEmpty else { stop("That item has no password"); return }
            guard !app.isTerminated else { stop("\(target.name) closed. Nothing was typed"); return }
            // Only from Speedy Bot's own search (just closed), the target itself, or 1Password (its Touch ID prompt
            // leaves it in front): if the tech has moved to another app meanwhile, they are doing something else.
            let frontApp = NSWorkspace.shared.frontmostApplication
            let front = frontApp?.processIdentifier
            guard front == me || front == pid || OnePassword.isAuthorizing(frontApp) else {
                SpeedyShared.log.notice("1Password: pick stopped, \(frontApp?.bundleIdentifier ?? "another app", privacy: .public) is in front")
                stop("You moved to another app. Nothing was typed")
                return
            }
            // Back to the very window the key was pressed over.
            if let window = target.window { Paster.raise(pid: pid, window: window) }
            Paster.bringBack(app)
            for _ in 0..<30 where NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                try? await Task.sleep(for: .milliseconds(50))
            }
            try? await Task.sleep(for: .milliseconds(200))   // the target takes the keyboard back
            if stoppedByTech() { stop("Stopped. Nothing was typed"); return }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, target.focus.stillFocused() else {
                stop("\(target.name) did not come back to the front. Nothing was typed")
                return
            }
            // ⇧: the remote PC may have no box active (its cursor not blinking). Wait for the tech to click the box, then
            // type where that click put the keyboard.
            if how.onClick, target.pageHost == nil, let windowID = target.windowID {
                let lines = await target.screen?.value ?? []
                Toast.show("Click the box in the session to type the password there", seconds: 5)
                SpeedyShared.log.notice("1Password: waiting for a click in the session")
                let outcome = await SessionClick.next(windowID: windowID, pid: pid, seconds: 5,
                                                      addressBar: OnePassword.addressBarBands(in: lines), stopped: { stoppedByTech() })
                if case .cancelled(let why) = outcome {
                    SpeedyShared.log.notice("1Password: click wait ended: \(why, privacy: .public)")
                    stop("\(why). Nothing was typed")
                    return
                }
                SpeedyShared.log.notice("1Password: clicked in the session")
                if stoppedByTech() { stop("Stopped. Nothing was typed"); return }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, target.focus.stillFocused() else {
                    stop("\(target.name) is no longer in front. Nothing was typed")
                    return
                }
            }
            // On this Mac: still the same site, and the keyboard on the page (a redirect or a click elsewhere meanwhile
            // must not get the password).
            if let expected = target.pageHost {
                let page = await OnePassword.browserPage(pid: pid)
                guard page.host == expected, !page.inBrowserField else { stop("The page changed. Nothing was typed"); return }
                if stoppedByTech() { stop("Stopped. Nothing was typed"); return }
            }
            if TextTyper.capsLockOn { stop("Caps Lock is on. Turn it off and press Password again"); return }
            // What to type: the button pressed, fitted to a Windows sign-in or admin prompt in the session (the user as
            // that PC's own account, then Enter).
            var prompt: WindowsPrompt?
            if target.pageHost == nil, let screen = target.screen {
                if var found = WindowsPrompt.showing(in: await screen.value) {
                    // That was read when the search opened. A prompt answered or timed out since then must not leave
                    // the password, and an Enter, to whatever has the keyboard now: the screen is read again.
                    if let windowID = target.windowID {
                        var again = await SessionProbe.screenLines(windowID: windowID)
                        if let lines = again, WindowsPrompt.showing(in: lines) == nil {
                            try? await Task.sleep(for: .milliseconds(400))   // a redraw caught halfway
                            again = await SessionProbe.screenLines(windowID: windowID)
                        }
                        if stoppedByTech() { stop("Stopped. Nothing was typed"); return }
                        if let lines = again {
                            guard let now = WindowsPrompt.showing(in: lines) else {
                                stop("The Windows sign-in is no longer showing. Nothing was typed")
                                return
                            }
                            found = now
                        }
                        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, target.focus.stillFocused() else {
                            stop("\(target.name) is no longer in front. Nothing was typed")
                            return
                        }
                    }
                    if found == .lockScreen, let windowID = target.windowID {
                        // A bare Shift tap lifts the lock screen picture; then the screen is read again.
                        WindowsPrompt.wake()
                        try? await Task.sleep(for: .milliseconds(1300))
                        if stoppedByTech() { stop("Stopped. Nothing was typed"); return }
                        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, target.focus.stillFocused() else {
                            stop("\(target.name) is no longer in front. Nothing was typed")
                            return
                        }
                        found = WindowsPrompt.afterWake(await SessionProbe.screenLines(windowID: windowID) ?? [])
                    }
                    prompt = found
                }
            }
            let typed: String
            switch kind.text(username: secrets.username, password: password, prompt: prompt) {
            case .refuse(let why): stop(why); return
            case .text(let t): typed = t
            }
            // Enter after the password, a moment after its last key: a Windows sign-in's own, or as chosen in Settings.
            // After a click (⇧), never: that click may not have been on the password box.
            let (text, asked) = PasswordEnter.split(typed, prompt: prompt, kind: kind, byReturn: how.byReturn, setting: PasswordEnter.current)
            let enter = how.onClick ? nil : asked
            let note = " (\(kind.rawValue)\(prompt.map { ", Windows \(String(describing: $0))" } ?? "")\(how.onClick ? ", after a click" : "")\(enter.map { ", then Enter: \($0)" } ?? ""))"
            guard !self.typing, let (plan, options) = self.typingPlan(text, secret: true), !plan.keys.isEmpty else { stop(nil); return }
            SpeedyShared.log.notice("1Password: typing a pick into \(target.pageHost == nil ? "the session" : "the browser", privacy: .public)\(note, privacy: .public)")
            self.pickInFlight = false
            self.start(plan: plan, options: options, focus: target.focus, releaseKey: CGKeyCode(kVK_Return), retry: "Password", enterAfter: enter != nil)
        }
    }

    // MARK: typing

    /// `releaseKey`: the key that started this (the shortcut's, or Return in the 1Password search), which has to be
    /// up before anything is typed.
    /// `retry`: what the "let go of the keys" note says to press again (the shortcut when nil).
    /// `enterAfter`: press Enter once all of it is typed (a 1Password pick's password; see `PasswordEnter`).
    private func start(plan: TypingPlan, options: TypingOptions, focus: FocusProbe, releaseKey: CGKeyCode? = nil, retry: String? = nil,
                       enterAfter: Bool = false) {
        typing = true
        targetPID = focus.pid
        retryLabel = retry ?? state.typingShortcutLabel
        // A 1Password pick has been stoppable since it was picked, and was checked just now; the shortcut starts fresh.
        if releaseKey == nil { cancelled.set(false) }
        sessionInFront.set(true)
        escKey?.register()
        returnWanted = false
        self.enterAfter = enterAfter
        justTyped = nil
        // Not for text that presses Enter itself partway (a command line): that press would be taken as well.
        if !plan.pressesEnter { returnKeys.forEach { $0.register() } }
        state.typing = true
        SpeedyShared.log.notice("typing started")   // no lengths: the clipboard is often a password

        let cancelled = self.cancelled, sessionInFront = self.sessionInFront, hotKeyCode = releaseKey ?? self.hotKeyCode
        DispatchQueue.global(qos: .userInitiated).async {
            // The remote has already seen the real Cmd and Shift go down. Typing before they come back up
            // would turn every letter into a Windows-key shortcut on the other end.
            let wait = TextTyper.waitForPhysicalRelease(key: hotKeyCode, timeout: 3.0)
            let released = wait.released
            SpeedyShared.log.notice("typing wait: \(wait.waitedMs) ms, keyboard held keys=\(wait.sawHardware), software-only=\(wait.sawSoftwareOnly)")
            var posted = 0
            if released {
                usleep(120_000)   // let the key-ups reach the remote first
                posted = TextTyper.post(plan, options: options) {
                    let why = cancelled.get() ? "Esc or switched off" : !sessionInFront.get() ? "another app came to the front"
                        : TextTyper.physicalCommandKeysDown() ? "⌘, ⌃ or ⌥ held while typing" : !focus.stillFocused() ? "the session's window lost the keyboard" : nil
                    if let why { SpeedyShared.log.notice("typing stopped: \(why, privacy: .public)") }
                    return why != nil
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.finish(released: released, posted: posted, total: plan.keys.count, focus: focus)
                }
            }
        }
    }

    /// Return, pressed while text was being typed.
    private func returnPressed() {
        if typing {
            returnWanted = true
            SpeedyShared.log.notice("typing: Return waits until the text is all typed")
        } else if let last = justTyped, Date().timeIntervalSince(last.at) < 0.5 {
            justTyped = nil
            pressReturn(last.focus)
        }
    }

    /// The tech's own Return, after the text it belongs to, if the keyboard is still where the text went.
    private func pressReturn(_ focus: FocusProbe) {
        guard !cancelled.get(), NSWorkspace.shared.frontmostApplication?.processIdentifier == focus.pid, focus.stillFocused() else {
            Toast.show("Enter was not pressed: the window it was typed into is no longer in front", seconds: 2.5)
            return
        }
        TextTyper.postKey(CGKeyCode(kVK_Return), source: TextTyper.makeSource())
        SpeedyShared.log.notice("typing: Return pressed after the text")
    }

    /// Return a tenth of a second after the last key (`PasswordEnter.delay`), so the remote has all of the text first.
    private func pressReturnSoon(_ focus: FocusProbe) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: PasswordEnter.delay)
            guard let self else { return }
            // Something started meanwhile has the keyboard now (the 1Password panel would take this Enter as a pick).
            if self.typing || self.pickInFlight || self.picker.isOpen {
                SpeedyShared.log.notice("typing: Return not pressed, something else started")
                return
            }
            self.pressReturn(focus)
        }
    }

    private func finish(released: Bool, posted: Int, total: Int, focus: FocusProbe) {
        returnKeys.forEach { $0.unregister() }   // before Return is pressed below, or it would be taken too
        // The tech's Return during the typing and an Enter the pick asked for are one and the same press.
        let wanted = returnWanted || enterAfter
        returnWanted = false
        enterAfter = false
        if released, posted == total {
            if wanted { pressReturnSoon(focus) } else { justTyped = (focus, Date()) }
        }
        typing = false
        localRun = false
        resyncShortcuts()
        state.typing = false
        escKey?.unregister()
        let outcome = !released ? "modifiers still held" : posted < total ? "stopped early" : "complete"
        SpeedyShared.log.notice("typing finished: \(outcome, privacy: .public)")
        if !released {
            Toast.show("Let go of the keys, then press \(retryLabel) again", seconds: 3)
        } else if posted < total {
            Toast.show(wanted ? "Typing stopped partway. Enter was not pressed" : "Typing stopped partway", seconds: 2.5)
        }
    }
}
