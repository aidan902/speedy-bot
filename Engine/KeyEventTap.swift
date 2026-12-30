// The key taps behind "⌘Space and ⌘Tab go to the remote session": they hand a system shortcut to the session app
// in front before macOS acts on it itself. Needs the Accessibility permission; without it macOS refuses the taps.
//
// Two taps, at the point where keyboard events enter the system (ahead of macOS's own shortcut handling):
//  - a watcher that only hears modifier keys. It changes nothing and holds nothing up.
//  - an active tap for key presses and releases, switched on by the watcher when Command goes down and off again
//    when the hold is over and no key it took is still down. Until then, other keys pass through it untouched.
// A key that belongs to the session is taken out of the stream and posted to the session app's process instead.
//
// Measured on macOS 15.8, 26.7 and 27.0 (GitHub's Mac runners, December 2026): a tap at either entry point gets
// ⌘Tab and ⌘Space before macOS acts on them; a key posted to another app's process arrives there, press and
// release, also in a Java window like the ScreenConnect client's. The key tap is on in time for a key that
// follows Command the way fingers press it. A key that goes down in the very same instant as Command can get
// by before the key tap is on: this Mac then acts on it, and the whole hold is kept here. `watch` finds the key
// down already as Command goes down; where the system has not listed it yet, the router sees its release come
// by without its press. A press and release that both get by (a program can send them that fast, fingers
// cannot) leave no trace: a second press later in that hold is then asked about like any other.
// The system's list of held keys follows a press only once the press is past the taps (measured there with
// keys entered by a program; a real keyboard could not be tried). So a "not down" answer about the very press a
// tap is looking at is never acted on, and the list is believed about a key this tap took out of the stream only
// once it has shown that key as down (see `tidy`).
// What the ScreenConnect client then does with a key could not be measured there: `--check-session-keys` shows it.
//
// An active tap holds up the key presses it sees until its callback returns. So both taps are served on a thread
// of their own, which waits for the main thread only for the few quick steps `check` and `stop` take under the
// same lock, and they only exist while a session app is in front.
//
// Swift 6: two things here must stay as they are, because breaking them still compiles.
//  - The callbacks stay plain functions at file scope, and this class stays off the main actor. Written as a
//    closure inside main-actor code, a callback compiles and then stops the app the first time the taps' thread
//    calls it (Swift checks the thread of a closure handed to a C API).
//  - Decide and Report stay @Sendable. Without it, a closure made in main-actor code counts as main-actor code
//    and is run on the taps' thread with no check at all.
import CoreGraphics
import Foundation
import os

public final class KeyEventTap: @unchecked Sendable {
    /// Is this shortcut for the session right now? Asked on the taps' thread, at most once per hold of Command,
    /// with the session app's process and the shortcut's key. It must answer quickly.
    public typealias Decide = @Sendable (_ client: pid_t, _ keyCode: UInt16) -> Bool
    /// Told once, on the taps' thread, when macOS switched a tap off itself. The taps are gone by then.
    public typealias Report = @Sendable (_ why: SwitchOff) -> Void
    /// Told, on the taps' thread, of every key press and release that was kept from this Mac: sent to the
    /// session (`.redirect`) or dropped (`.swallow`). For `--check-session-keys`; it must return at once.
    public typealias Trace = @Sendable (_ keyCode: UInt16, _ down: Bool, _ verdict: SessionKeyRouter.Verdict) -> Void
    /// Told, on the taps' thread, when a hold of Command is kept on this Mac by one of the rules here, without
    /// `decide` being asked. For `--check-session-keys`; it must return at once.
    public typealias Kept = @Sendable (_ why: KeptHere) -> Void

    /// Why a hold of Command stays on this Mac without the pointer being asked.
    public enum KeptHere: String, Sendable {
        case downBeforeCommand = "a shortcut key was down before ⌘ was"
        case otherKeyUnseen = "another shortcut key is down whose press did not come by in this hold"
        case releaseUnseenPress = "a shortcut key was let go whose press never came by"
        case tooLate = "a key press reached Speedy Bot too late to be sent to the session safely"
        case heldBeforeCommand = "a shortcut key has been held down since before ⌘ was"
        case screenshot = "a screenshot was started in this hold"
    }

    /// Where the taps sit. The earliest point comes first: there a key that follows Command by about a millisecond
    /// is caught (one in the very same instant may not be, see the top of this file). (Apple's reference keeps
    /// that point for root, but an app with the Accessibility permission is given it; the login session is what is
    /// left if macOS ever refuses.)
    public enum Placement: String, Sendable, CaseIterable {
        case system = "where keyboard events enter the system"
        case session = "where keyboard events enter the login session"

        var location: CGEventTapLocation { self == .system ? .cghidEventTap : .cgSessionEventTap }
    }

    /// How a key that belongs to the session gets there.
    public enum Delivery: String, Sendable {
        /// Posted to the session app's process.
        case process
        /// Put back into the stream behind macOS's own shortcut handling, for whichever app has the keyboard.
        case frontApp = "front"
    }

    /// Mac shortcuts for the remote machine, beyond ⌘Space and ⌘Tab: ⌘V types this Mac's clipboard into the session,
    /// and over a Windows session holds of ⌘ and ⌥ become what Windows means by them (see WindowsKeyMap).
    public struct Translation: Sendable {
        /// Is the pointer over a session window right now, and is its machine Windows? Asked on the taps' thread, at
        /// a press of ⌘ or ⌥ (Windows) or of ⌘V; it must answer quickly.
        /// `windows` / `mac`: the machine is known to be that (neither: not known yet, and nothing is changed).
        public var locate: @Sendable (_ client: pid_t) -> (onSession: Bool, windows: Bool, mac: Bool)
        /// The Mac key codes of Q, V, Z, Y and S on the layout in use.
        public var letters: WindowsKeyMap.Letters
        /// ⌘V over a session types this Mac's clipboard there.
        public var commandV: Bool
        /// Over a Windows session, holds of ⌘ and ⌥ are translated.
        public var windowsKeys: Bool
        /// Told, on the taps' thread, to type the clipboard into the session in front. It must return at once.
        public var typeClipboard: @Sendable () -> Void
        /// This Mac's own shortcuts (Speedy Bot's typing, capture and password keys, the screenshot keys, Lock Screen):
        /// pressed in a Windows hold, they stay with this Mac, and so does the rest of that hold.
        public var local: Set<LocalShortcut> = []

        public init(locate: @escaping @Sendable (_ client: pid_t) -> (onSession: Bool, windows: Bool, mac: Bool), letters: WindowsKeyMap.Letters,
                    commandV: Bool, windowsKeys: Bool, typeClipboard: @escaping @Sendable () -> Void) {
            self.locate = locate; self.letters = letters; self.commandV = commandV; self.windowsKeys = windowsKeys
            self.typeClipboard = typeClipboard
        }
    }

    /// A key with the modifier keys held with it (CGEventFlags bits within SessionKeyRouter.modifierMask).
    public struct LocalShortcut: Hashable, Sendable {
        public var keyCode: UInt16
        public var modifiers: UInt64
        public init(keyCode: UInt16, modifiers: UInt64) { self.keyCode = keyCode; self.modifiers = modifiers }
    }

    /// A hold of ⌘ or ⌥ over a Windows session: this Mac's modifier keys are held back, and what is pressed in the
    /// hold is sent to the session as the Windows keys it stands for.
    private struct WindowsHold {
        /// The modifier keys the session app has been told are down (the remote machine holds them).
        var remote: Set<WindowsModifier>
        /// This Mac's modifier keys as the hold's own events left them (CGEventFlags bits). Held back before macOS
        /// heard of them, ⌘ and ⌥ may not show in the flags of the keys pressed meanwhile.
        var physical: UInt64
        /// Keys pressed in the hold whose release is still to come: this Mac's key → the key sent for it.
        var sent: [UInt16: UInt16] = [:]
        /// Keys whose press typed the clipboard (⌘V): their repeats and release go nowhere.
        var typed: Set<UInt16> = []
        /// ⌘V was pressed: the clipboard is typed once the hold is over and the session holds nothing.
        var typeOnEnd = false
        /// ⌘Tab opened the Windows app switcher: Tab, Esc, the arrows and Return go to it with Alt held.
        var switching = false
        /// One of this Mac's own shortcuts was pressed: the rest of the hold is this Mac's, untranslated.
        var local = false
        /// The system's table of held keys has shown ⌘ or ⌥ down in this hold: only then is it believed when it says
        /// they are up (a modifier this tap took out of the stream may never be listed).
        var listedDown = false
    }

    public enum SwitchOff: Sendable {
        /// A callback took longer than macOS waits.
        case tooSlow
        /// macOS wanted the keyboard to itself.
        case bySystem
    }

    /// Stamped on every event this class posts, so the taps leave them alone if they ever see one ("SpBtKeys").
    static let marker: Int64 = 0x5370_4274_4B65_7973
    /// An answer older than this is not acted on: by then macOS may have given up waiting and let the key
    /// through, and sent to the session as well it would work on both machines. (macOS waits about a second.)
    static let patience: UInt64 = 250_000_000

    private let client: pid_t
    private let delivery: Delivery
    private let decide: Decide
    private let report: Report
    private let trace: Trace?
    private let kept: Kept?
    private let translation: Translation?
    private let lock = NSLock()
    // Everything below is guarded by `lock`.
    private var router: SessionKeyRouter
    /// The active tap: key presses and releases.
    private var keys: CFMachPort?
    /// The watcher: modifier keys.
    private var watcher: CFMachPort?
    private var placement: Placement?
    /// The watcher only listens (false: macOS would only give an active one).
    private var listening = true
    /// What this class last asked of the key tap.
    private var keysOn = false
    private var stopped = false
    /// The taps' thread's run loop, once it is serving them.
    private var loop: CFRunLoop?
    /// How many modifier-key events the watcher has heard, and how many `check` last knew of.
    private var heard: UInt32 = 0
    private var heardBefore: UInt32 = 0
    /// The system's own count of modifier-key events when the watcher was last known to be hearing them.
    private var countedThen: UInt32 = 0
    /// Taken keys that the system's list of held keys has shown as down since they were taken (see `tidy`).
    private var listed: Set<UInt16> = []
    /// The unit the last key event's stamp was read in (see EventAge).
    private var stampUnit: EventAge.Unit?
    /// A hold of ⌘ or ⌥ over a Windows session being translated, if any.
    private var windowsHold: WindowsHold? {
        // Typing in progress stops for a held ⌘ or ⌥, and the system's list may not show one that is kept here.
        didSet { if (windowsHold == nil) != (oldValue == nil) { TextTyper.modifierHeldBack = windowsHold != nil } }
    }
    /// ⌘V presses (outside such a hold) that typed the clipboard: their repeats and release go nowhere either.
    private var typedV: Set<UInt16> = []
    /// The modifier flags of the last modifier event the watcher saw (whether ⌘ or ⌥ was already down).
    private var lastModifiers: UInt64 = 0

    /// `client`: the session app the shortcuts go to. `guarded`: see SessionKeyRouter.guarded.
    public init(client: pid_t, shortcuts: [SystemShortcut], guarded: Set<UInt16> = [], delivery: Delivery = .process,
                decide: @escaping Decide, report: @escaping Report, trace: Trace? = nil, kept: Kept? = nil,
                translation: Translation? = nil) {
        self.client = client
        self.delivery = delivery
        self.decide = decide
        self.report = report
        self.trace = trace
        self.kept = kept
        self.translation = translation
        router = SessionKeyRouter(shortcuts: shortcuts, guarded: guarded)
    }

    private static func mask(_ types: CGEventType...) -> CGEventMask {
        types.reduce(0) { $0 | CGEventMask(1) << $1.rawValue }
    }

    private static var now: UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    /// Running under Rosetta. The clock's ticks then read as nanoseconds here, while a key from the keyboard may
    /// still be stamped in the chip's own ticks, which on Apple silicon last 125/3 ns (its 24 MHz clock).
    private static let translated: Bool = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &value, &size, nil, 0) == 0 && value == 1
    }()
    /// How many nanoseconds a tick of the system's clock lasts: numer / denom.
    private static let ticks: (numer: UInt32, denom: UInt32) = {
        if translated { return (125, 3) }
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.numer > 0, info.denom > 0 else { return (1, 1) }
        return (info.numer, info.denom)
    }()

    /// How long ago a key event happened (see EventAge), in nanoseconds. nil: its stamp does not say.
    private static func age(of event: CGEvent, now: UInt64) -> (nanoseconds: UInt64, unit: EventAge.Unit)? {
        // Under Rosetta the ticks are worked out from the same clock, as the chip would count them.
        let nowTicks = translated ? now / 125 * 3 : mach_absolute_time()
        return EventAge.of(stamp: event.timestamp, nowNanos: now, nowTicks: nowTicks, tickNumer: ticks.numer, tickDenom: ticks.denom)
    }

    /// Modifier-key presses and releases on the keyboard itself, as the system counts them.
    private static var modifierEvents: UInt32 { CGEventSource.counterForEventType(.hidSystemState, eventType: .flagsChanged) }
    /// This many of them counted and none heard: the watcher is being shown nothing.
    static let unheardLimit: UInt32 = 8

    /// Creates the taps and the thread that serves them, at the first of these places macOS allows. Returns where
    /// they sit, or nil when macOS refuses them (no Accessibility permission). Taps that were stopped are not
    /// started again: make new ones.
    public func start(at places: [Placement] = Placement.allCases) -> Placement? {
        lock.lock(); defer { lock.unlock() }
        if stopped { return nil }
        if let placement { return placement }
        // The callbacks use this object for as long as the taps' thread runs; serve() gives it back.
        let me = Unmanaged.passRetained(self)
        for place in places {
            // The key tap first: this is the one macOS refuses without the permission.
            guard let keys = CGEvent.tapCreate(tap: place.location, place: .headInsertEventTap, options: .defaultTap,
                                               eventsOfInterest: Self.mask(.keyDown, .keyUp),
                                               callback: sessionKeyTapCallback, userInfo: me.toOpaque()) else { continue }
            // A tap is created switched on. This one stays off until Command goes down.
            CGEvent.tapEnable(tap: keys, enable: false)
            // Translating Windows holds means holding ⌘ and ⌥ back: then the watcher has to be an active tap.
            var listening = translation?.windowsKeys != true
            var watcher = listening ? CGEvent.tapCreate(tap: place.location, place: .headInsertEventTap, options: .listenOnly,
                                                        eventsOfInterest: Self.mask(.flagsChanged),
                                                        callback: sessionKeyWatcherCallback, userInfo: me.toOpaque()) : nil
            if watcher == nil {
                listening = false
                watcher = CGEvent.tapCreate(tap: place.location, place: .headInsertEventTap, options: .defaultTap,
                                            eventsOfInterest: Self.mask(.flagsChanged),
                                            callback: sessionKeyWatcherCallback, userInfo: me.toOpaque())
                // An active tap that nobody serves yet would hold modifier keys up: off until serve() runs.
                if let watcher { CGEvent.tapEnable(tap: watcher, enable: false) }
            }
            guard let watcher else { CFMachPortInvalidate(keys); continue }
            self.keys = keys
            self.watcher = watcher
            self.listening = listening
            placement = place
            countedThen = Self.modifierEvents
            // A hold of Command that is already under way began before anyone was watching: it stays with this
            // Mac. (Read after the listening watcher exists, so no change of Command can slip in between.)
            if CGEventSource.flagsState(.hidSystemState).contains(.maskCommand) {
                _ = router.handle(.flagsChanged, keyCode: 0, flags: SessionKeyRouter.command, decide: { false })
                router.keepLocal()
            }
            let thread = Thread { [self] in self.serve() }
            thread.name = "net.fm.speedybot.session-keys"
            thread.qualityOfService = .userInteractive
            thread.start()
            return place
        }
        me.release()
        return nil
    }

    /// True when the watcher only listens (the usual case), false when macOS would only give an active one.
    public var watcherOnlyListens: Bool {
        lock.lock(); defer { lock.unlock() }
        return listening
    }

    /// The unit the stamp of the last key event seen was read in. nil: none seen yet, or its stamp said nothing.
    public var lastStampUnit: EventAge.Unit? {
        lock.lock(); defer { lock.unlock() }
        return stampUnit
    }

    /// The taps' thread: serves them until stop(), or until macOS switches one off.
    private func serve() {
        lock.lock()
        if !stopped, let keys, let watcher {
            let current = CFRunLoopGetCurrent()
            CFRunLoopAddSource(current, CFMachPortCreateRunLoopSource(nil, watcher, 0), .commonModes)
            CFRunLoopAddSource(current, CFMachPortCreateRunLoopSource(nil, keys, 0), .commonModes)
            loop = current
            CGEvent.tapEnable(tap: watcher, enable: true)
            lock.unlock()
            CFRunLoopRun()
            lock.lock()
        }
        // The run loop has ended (or never began), so no callback is running or can start.
        let ports = [keys, watcher]
        keys = nil
        watcher = nil
        loop = nil
        lock.unlock()
        for case let port? in ports { CFMachPortInvalidate(port) }
        Unmanaged.passUnretained(self).release()   // what start() took for the callbacks
    }

    /// Removes the taps for good. Keys whose press went to the session are let go there.
    public func stop() {
        lock.lock(); defer { lock.unlock() }
        shutDown()
    }

    /// Call with the lock held. Switches both taps off, lets go of held keys and ends the taps' thread, which
    /// then removes the taps.
    private func shutDown() {
        guard !stopped else { return }
        stopped = true
        // Switched off before anything else: a tap that is on but not answered holds key presses up.
        keysOn = false
        if let keys { CGEvent.tapEnable(tap: keys, enable: false) }
        if let watcher { CGEvent.tapEnable(tap: watcher, enable: false) }
        release(router.reset())
        if windowsHold != nil { endWindowsHold(physical: 0) }
        typedV = []
        listed = []
        if let loop {
            // Asked from inside the run loop: CFRunLoopStop from outside is ignored by a run loop that has not
            // begun to run yet, and the thread would then wait forever.
            CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
            CFRunLoopWakeUp(loop)
        }
    }

    /// Called now and then from outside (the main thread): puts right what a missed event left behind. Returns
    /// false when macOS is not showing the watcher the keyboard: Command is down and it has not noticed, or the
    /// system has counted modifier keys and it has heard none of them. (macOS can hand out a tap and then show
    /// it nothing, when the permission is not the one it wants.)
    public func check() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, loop != nil else { return true }
        let physical = CGEventSource.flagsState(.hidSystemState).rawValue
        if var h = windowsHold {
            if physical & (SessionKeyRouter.command | SessionKeyRouter.option) != 0 {
                h.listedDown = true
                windowsHold = h
            } else if h.listedDown || Permissions.secureInputActive {
                // ⌘ and ⌥ are up and the hold never heard it (a password field had the keyboard, say). Believed only
                // once the table has shown them down: the press that began the hold was taken and may never be listed.
                endWindowsHold(physical: physical)
                setKeys()
            }
        }
        let held = physical & SessionKeyRouter.command != 0
        if held, !router.commandIsDown { return false }
        // Command can be held by a program instead of on the keyboard (a macro tool, a mouse button made into ⌘).
        // The keyboard's own list does not show that; the login session's does, and Tab is still ⌘Tab meanwhile.
        if !held, !CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand) {
            // Command is up. If its release was missed, the hold ends here; keys still held for the session are
            // let go if they are up as well.
            if router.commandIsDown { _ = router.handle(.flagsChanged, keyCode: 0, flags: 0, decide: { false }) }
            tidy()
            setKeys()
        }
        // Only where the taps sit at the keyboard's own entry point do the two counts speak of the same events.
        guard placement == .system else { return true }
        let counted = Self.modifierEvents
        if heard != heardBefore {
            heardBefore = heard
            countedThen = counted
        } else if counted &- countedThen >= Self.unheardLimit {
            return false
        }
        return true
    }

    /// Call with the lock held. Brings the key tap in line with what the router needs.
    private func setKeys() {
        let wanted = router.wantsKeys || windowsHold != nil || !typedV.isEmpty
        guard wanted != keysOn, let keys else { return }
        keysOn = wanted
        CGEvent.tapEnable(tap: keys, enable: wanted)
    }

    /// Call with the lock held, while Command is up. A key that was taken and has lost its release (a password
    /// field took the keyboard meanwhile, say) is let go: the session is told so.
    ///
    /// Whether a taken key is still down cannot simply be read off the system's list of held keys: a press this
    /// tap took out of the stream may never get onto that list. So the list is believed only about a key it
    /// has shown as down since the key was taken. Any other taken key is let go when a password field has the
    /// keyboard, because its release will not be seen; otherwise its release is waited for, until the key is
    /// pressed again (see `key`) or the taps are removed. A key let go because a password field has the keyboard
    /// may still be down: its real release then reaches the app in front the ordinary way.
    private func tidy() {
        let hidden = Permissions.secureInputActive
        release(router.dropReleased { key in
            if CGEventSource.keyState(.hidSystemState, key: CGKeyCode(key)) {
                listed.insert(key)
                return true
            }
            return !listed.contains(key) && !hidden
        })
        listed = listed.filter { router.holds($0) }
    }

    /// Lets go, in the session app, of keys whose press went there and whose release no longer will.
    /// Call with the lock held.
    private func release(_ keys: [UInt16]) {
        guard !keys.isEmpty else { return }
        let source = CGEventSource(stateID: .privateState)
        for key in keys {
            guard let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: false) else { continue }
            up.flags = []
            up.setIntegerValueField(.eventSourceUserData, value: Self.marker)
            deliver(up)
        }
    }

    private func deliver(_ event: CGEvent) {
        switch delivery {
        case .process: event.postToPid(client)
        case .frontApp: event.post(tap: .cgAnnotatedSessionEventTap)
        }
    }

    /// Events this class posted itself, and Speedy Bot's own typing into the session, are nobody's shortcut.
    private static func isOurs(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker
            || event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
    }

    /// A modifier key went down or up (the watcher). True when it was taken out of the stream: only ⌘ and ⌥ starting
    /// a hold over a Windows session, and the modifier keys during such a hold.
    fileprivate func watch(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard type == .flagsChanged else { switchedOff(type); return false }
        let ours = Self.isOurs(event)
        let flags = event.flags.rawValue
        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let arrived = Self.now
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return false }
        heard &+= 1
        guard !ours else { return false }
        let previous = lastModifiers
        lastModifiers = flags & SessionKeyRouter.modifierMask
        let wasDown = router.commandIsDown
        _ = router.handle(.flagsChanged, keyCode: 0, flags: flags, decide: { false })
        if let h = windowsHold, h.local, WindowsKeyMap.modifierKeys.contains(keyCode) {
            // A hold one of this Mac's own shortcuts took back. Its modifier keys still stay away from the session
            // app (seen there with ⌘ set, a Shift let go could make it press the Windows key); this Mac's shortcut
            // goes by the flags of its key, which carry them.
            windowsHold!.physical = flags & SessionKeyRouter.modifierMask
            // A Shift the session has held since before the hold is let go there too, or all that follows arrives shifted.
            hold(Self.stillHeld(h.remote, physical: flags))
            if flags & (SessionKeyRouter.command | SessionKeyRouter.option) == 0 { windowsHold = nil }
            setKeys()
            return true
        }
        if windowsHold != nil {
            if WindowsKeyMap.modifierKeys.contains(keyCode) {
                // This Mac's modifier keys stay here during the hold; the session has the ones the hold sent.
                windowsHold!.physical = flags & SessionKeyRouter.modifierMask
                if flags & (SessionKeyRouter.command | SessionKeyRouter.option) == 0 {
                    let typeNow = windowsHold!.typeOnEnd
                    endWindowsHold(physical: flags)
                    // ⌘V in the hold: typed now that the session holds nothing.
                    if typeNow { translation?.typeClipboard() }
                }
                setKeys()
                return true
            }
            // Caps Lock, fn: passed on, with the session's modifier keys in place of this Mac's.
            event.flags = CGEventFlags(rawValue: (flags & ~SessionKeyRouter.modifierMask) | Self.flags(of: windowsHold!.remote))
            return false
        }
        if let translation, translation.windowsKeys, previous & (SessionKeyRouter.command | SessionKeyRouter.option) == 0,
           startsHold(keyCode: keyCode, flags: flags) {
            // Asked without the lock, like a shortcut's answer.
            lock.unlock()
            let answer = translation.locate(client)
            lock.lock()
            guard !stopped else { return false }
            if answer.onSession, answer.windows, Self.now - arrived <= Self.patience, windowsHold == nil {
                // The session has had the modifier keys held before this one the ordinary way.
                var remote: Set<WindowsModifier> = []
                if flags & SessionKeyRouter.shift != 0 { remote.insert(.shift) }
                if flags & SessionKeyRouter.control != 0 { remote.insert(.control) }
                windowsHold = WindowsHold(remote: remote, physical: flags & SessionKeyRouter.modifierMask)
                setKeys()
                return true
            }
        }
        setKeys()
        // Command has just gone down and a shortcut key is down already: pressed in the very same instant, it
        // came by before the key tap was on, and this Mac is acting on it (or it was being held, which is no
        // press of the shortcut at all). Nothing later in this hold may go to the session, or one hold would
        // work on both machines. Asked after the key tap is on, so no press can slip in between the two.
        // (A press that is still on its way through other programs' taps is not listed as down yet. Then the
        // router keeps the hold here when the key's release comes by, and `key` when another shortcut follows.)
        if !wasDown, router.commandIsDown, router.wantsKeys, shortcutKeyIsDownUnseen() {
            router.keepLocal()
            setKeys()
            keptHere(.downBeforeCommand)
        }
        return false
    }

    /// This modifier event is ⌘ or ⌥ going down with neither of them down before it: a hold that may be translated.
    private func startsHold(keyCode: UInt16, flags: UInt64) -> Bool {
        let bit: UInt64
        switch keyCode {
        case 54, 55: bit = SessionKeyRouter.command
        case 58, 61: bit = SessionKeyRouter.option
        default: return false
        }
        return flags & bit != 0 && flags & (SessionKeyRouter.command | SessionKeyRouter.option) == bit
    }

    // MARK: Windows holds (all called with the lock held)

    private static func flags(of mods: Set<WindowsModifier>) -> UInt64 { mods.reduce(0) { $0 | $1.macFlag } }

    /// What the session goes on holding in a hold this Mac took back: only a Shift or Control still down here.
    static func stillHeld(_ remote: Set<WindowsModifier>, physical: UInt64) -> Set<WindowsModifier> {
        remote.filter { ($0 == .shift || $0 == .control) && physical & $0.macFlag != 0 }
    }

    /// Tells the session app a modifier key went down or up; `after`: what is held once it has.
    private func sendModifier(_ m: WindowsModifier, down: Bool, after: Set<WindowsModifier>) {
        guard let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: CGKeyCode(m.macKeyCode), keyDown: down) else { return }
        e.type = .flagsChanged
        e.flags = CGEventFlags(rawValue: Self.flags(of: after))
        e.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        deliver(e)
    }

    /// Brings what the session holds to `target`: lets go of what is not wanted first, then presses what is missing.
    private func hold(_ target: Set<WindowsModifier>) {
        guard var h = windowsHold, h.remote != target else { return }
        for m in h.remote.subtracting(target).sorted(by: >) { h.remote.remove(m); sendModifier(m, down: false, after: h.remote) }
        for m in target.subtracting(h.remote).sorted() { h.remote.insert(m); sendModifier(m, down: true, after: h.remote) }
        windowsHold = h
    }

    private func sendKey(_ key: UInt16, down: Bool) {
        guard let h = windowsHold, let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: CGKeyCode(key), keyDown: down) else { return }
        e.flags = CGEventFlags(rawValue: Self.flags(of: h.remote))
        e.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        deliver(e)
    }

    /// The hold is over (⌘ and ⌥ are up, or the taps are going): keys still down are let go in the session, and its
    /// modifier keys are brought back to what this Mac's are (`physical`: CGEventFlags; 0 lets go of all of them).
    private func endWindowsHold(physical: UInt64) {
        guard let h = windowsHold else { return }
        if h.local {
            hold(Self.stillHeld(h.remote, physical: physical))
            windowsHold = nil
            return
        }
        for key in h.sent.values.sorted() { sendKey(key, down: false) }
        // A ⌘V still down: its repeats and release go nowhere, as outside a hold.
        typedV.formUnion(h.typed)
        var target: Set<WindowsModifier> = []
        if physical & SessionKeyRouter.shift != 0 { target.insert(.shift) }
        if physical & SessionKeyRouter.control != 0 { target.insert(.control) }
        hold(target)
        windowsHold = nil
    }

    /// A key went down or up during a Windows hold. True when it was taken out of the stream (always, but for the
    /// release of a key that went down before the hold began, which follows its press to the session).
    private func translate(_ kind: SessionKeyRouter.Kind, keyCode: UInt16, flags: UInt64, isRepeat: Bool, event: CGEvent) -> Bool {
        guard var h = windowsHold, let translation else { return false }
        if kind == .keyUp {
            if let key = h.sent.removeValue(forKey: keyCode) {
                windowsHold = h
                sendKey(key, down: false)
                trace?(keyCode, false, .redirect)
                return true
            }
            if h.typed.remove(keyCode) != nil { windowsHold = h; return true }
            event.flags = CGEventFlags(rawValue: (flags & ~SessionKeyRouter.modifierMask) | Self.flags(of: h.remote))
            return false
        }
        if isRepeat {
            // A key held down repeats: again on the remote, like any held key there. One held since before the hold
            // began, or one that typed the clipboard, does not.
            guard let key = h.sent[keyCode] else { return true }
            sendKey(key, down: true)
            return true
        }
        // Return in the same hold as ⌘V: the clipboard is not typed yet, so it would send what is there without it.
        if h.typeOnEnd, keyCode == 36 || keyCode == 76 {
            h.typed.insert(keyCode)
            windowsHold = h
            trace?(keyCode, true, .swallow)
            return true
        }
        // What is held: as the hold's own modifier events said, and whatever the key's flags add.
        let held = (flags & SessionKeyRouter.modifierMask) | h.physical
        if translation.local.contains(LocalShortcut(keyCode: keyCode, modifiers: held)) {
            // One of this Mac's own shortcuts: the session lets go of what the hold pressed, and this key and the rest
            // of the hold reach this Mac with the modifier keys that are really held.
            for key in h.sent.values.sorted() { sendKey(key, down: false) }
            h.sent = [:]
            windowsHold = h
            var base: Set<WindowsModifier> = []
            if held & SessionKeyRouter.shift != 0, h.remote.contains(.shift) { base.insert(.shift) }
            hold(base)
            windowsHold?.local = true
            typedV.formUnion(windowsHold?.typed ?? [])
            event.flags = CGEventFlags(rawValue: (flags & ~SessionKeyRouter.modifierMask) | held)
            return false
        }
        switch WindowsKeyMap.translate(keyCode: keyCode, flags: held, letters: translation.letters, commandV: translation.commandV,
                                       switching: h.switching) {
        case .typeClipboard:
            // Typed once ⌘ is let go: until then the session may still hold Ctrl, and ⌘ is not on the system's list.
            h.typed.insert(keyCode)
            h.typeOnEnd = true
            windowsHold = h
            trace?(keyCode, true, .swallow)
        case .press(let mods, let key):
            if let old = h.sent.removeValue(forKey: keyCode) { windowsHold = h; sendKey(old, down: false) }
            hold(mods)
            guard var now = windowsHold else { return true }
            now.sent[keyCode] = key
            if key == WindowsKeyMap.tab, mods.contains(.alt) { now.switching = true }
            windowsHold = now
            sendKey(key, down: true)
            trace?(keyCode, true, .redirect)
        }
        return true
    }

    /// Call with the lock held. The hold of Command in progress stays on this Mac by a rule here, not by the pointer.
    private func keptHere(_ why: KeptHere) {
        SpeedyShared.log.notice("session shortcuts: \(why.rawValue, privacy: .public); this hold of Command stays on this Mac")
        kept?(why)
    }

    /// Call with the lock held. One of the shortcut keys is down, and the router knows of no press of it. `except`:
    /// the key whose press is being looked at right now, which the system may or may not list as down already.
    private func shortcutKeyIsDownUnseen(except: UInt16? = nil) -> Bool {
        router.shortcuts.contains {
            $0.keyCode != except && !router.knows($0.keyCode) && CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0.keyCode))
        }
    }

    /// A key went down or up while the key tap is on. True when it was taken out of the stream.
    fileprivate func key(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let kind: SessionKeyRouter.Kind
        switch type {
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        default: switchedOff(type); return false
        }
        guard !Self.isOurs(event) else { return false }
        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags.rawValue
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let arrived = Self.now
        let age = Self.age(of: event, now: arrived)
        var late = (age?.nanoseconds ?? 0) > Self.patience

        lock.lock()
        guard !stopped else { lock.unlock(); return false }
        if let age { stampUnit = age.unit }
        if let h = windowsHold, h.local {
            // This Mac's own shortcut took the hold back: keys reach this Mac with the modifier keys really held.
            event.flags = CGEventFlags(rawValue: (flags & ~SessionKeyRouter.modifierMask) | h.physical)
            lock.unlock()
            return false
        }
        if windowsHold != nil {
            let taken = translate(kind, keyCode: keyCode, flags: flags, isRepeat: isRepeat, event: event)
            setKeys()
            lock.unlock()
            return taken
        }
        // ⌘V over a session known to be a Mac types this Mac's clipboard there. (Over Windows it is part of a hold; with
        // that off, or the machine not known yet, ⌘ reaches the remote as it always did and ⌘V is left alone: taken
        // here on Windows, it would leave the Windows key pressed alone and Start would open.)
        if kind == .keyUp, typedV.remove(keyCode) != nil { setKeys(); lock.unlock(); return true }
        if kind == .keyDown, isRepeat, typedV.contains(keyCode) { lock.unlock(); return true }
        if let translation, translation.commandV, kind == .keyDown, !isRepeat, !late, keyCode == translation.letters.v,
           flags & SessionKeyRouter.modifierMask == SessionKeyRouter.command, router.holdIsOpen || router.wantsKeys {
            lock.unlock()
            let answer = translation.locate(client)
            lock.lock()
            guard !stopped else { lock.unlock(); return false }
            if answer.onSession, answer.mac, Self.now - arrived <= Self.patience {
                typedV.insert(keyCode)
                translation.typeClipboard()
                trace?(keyCode, true, .swallow)
                setKeys()
                lock.unlock()
                return true
            }
        }
        if kind == .keyDown, !isRepeat, router.holds(keyCode) {
            // A new press of a key that was taken and never seen let go: its release was lost (a password field
            // had the keyboard for a moment, say). The session is told before this press goes anywhere.
            release(router.dropReleased { $0 != keyCode })
            listed.remove(keyCode)
        }
        var answer = false, asked = false
        if !late, router.needsDecision(kind, keyCode: keyCode, flags: flags, isRepeat: isRepeat) {
            if shortcutKeyIsDownUnseen(except: keyCode) {
                // The other shortcut's key is down and its press did not come by in this hold: most likely it went
                // down with Command, before the keys were being watched, and this Mac is acting on it. This one
                // stays here with it, so the hold is on one machine whichever way it was.
                router.keepLocal()
                keptHere(.otherKeyUnseen)
            } else {
                // Asked without the lock: the answer may take a few milliseconds, and stop() must never wait for it.
                lock.unlock()
                answer = decide(client, keyCode)
                asked = true
                late = Self.now - arrived > Self.patience
                lock.lock()
                guard !stopped else { lock.unlock(); return false }
            }
        }
        defer { lock.unlock() }
        let open = router.holdIsOpen
        let verdict = router.handle(kind, keyCode: keyCode, flags: flags, isRepeat: isRepeat, late: late, decide: { answer })
        if open, !router.holdIsOpen, !asked || late {
            // The router made the hold this Mac's by a rule of its own (an answer that came too late included).
            keptHere(kind == .keyUp ? .releaseUnseenPress
                     : !router.isShortcut(keyCode: keyCode, flags: flags) ? .screenshot
                     : late ? .tooLate : .heldBeforeCommand)
        }
        if kind == .keyUp {
            listed.remove(keyCode)
        } else if verdict != .pass, router.holds(keyCode), CGEventSource.keyState(.hidSystemState, key: CGKeyCode(keyCode)) {
            // The system lists this key as down although its press stops here: its list can be believed about it.
            listed.insert(keyCode)
        }
        if verdict == .redirect {
            // macOS does not pass on a key event that is marked as a repeat.
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
            event.setIntegerValueField(.eventSourceUserData, value: Self.marker)
            // Posted with the lock held, so a release from stop() can never overtake this press.
            deliver(event)
        }
        if verdict != .pass { trace?(keyCode, kind == .keyDown, verdict) }
        if late, kind == .keyDown, !isRepeat, verdict != .pass, router.isShortcut(keyCode: keyCode, flags: flags) {
            SpeedyShared.log.notice("session shortcuts: a key press reached Speedy Bot too late to be sent to the session safely; the session has this hold of Command, so the press was dropped")
        }
        if !router.commandIsDown { tidy() }
        setKeys()
        return verdict != .pass
    }

    /// A tap was switched off. macOS says so when this class did it as well, which is not news.
    private func switchedOff(_ type: CGEventType) {
        guard type == .tapDisabledByTimeout || type == .tapDisabledByUserInput else { return }
        lock.lock()
        guard !stopped, let keys, let watcher,
              !CGEvent.tapIsEnabled(tap: watcher) || (keysOn && !CGEvent.tapIsEnabled(tap: keys)) else { lock.unlock(); return }
        // macOS did it. Key events were missed meanwhile, so nothing here can be trusted any more: everything
        // is let go and removed. Whoever made these taps decides whether to make new ones.
        shutDown()
        lock.unlock()
        report(type == .tapDisabledByTimeout ? .tooSlow : .bySystem)
    }
}

/// The C callback of the watcher. As a listening tap what it returns changes nothing; as an active one (translating
/// Windows holds) returning nil takes the modifier event out of the stream.
private func sessionKeyWatcherCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                       userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let userInfo, Unmanaged<KeyEventTap>.fromOpaque(userInfo).takeUnretainedValue().watch(type, event) { return nil }
    return Unmanaged.passUnretained(event)
}

/// The C callback of the key tap. Returning the event passes it on; returning nil takes it out of the stream.
private func sessionKeyTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                   userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let userInfo, Unmanaged<KeyEventTap>.fromOpaque(userInfo).takeUnretainedValue().key(type, event) { return nil }
    return Unmanaged.passUnretained(event)
}
