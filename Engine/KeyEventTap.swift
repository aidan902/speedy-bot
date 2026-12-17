// An active keyboard event tap: hands a system shortcut (⌘Space, ⌘Tab) to the remote-session app in front,
// before macOS acts on it itself. Needs the Accessibility permission; without it the tap cannot be created.
//
// The tap sits where keyboard events enter the system, ahead of the system's own shortcut handling. A key that
// belongs to the session is taken out of the stream there and posted straight to the session app's process,
// which sends it on to the remote machine like any other key. (Tapping events and posting them to another
// process is the routing Quartz Event Services documents for CGEventPostToPid, and what other remote-desktop
// viewers do for the same shortcuts.)
//
// An active tap holds up every key press on the Mac until its callback returns. So it is served on a thread of
// its own that never waits for the main thread, and it is only switched on while a session app is in front.
//
// Swift 6: two things here must stay as they are, because breaking them still compiles.
//  - keyEventTapCallback stays a plain function at file scope, and this class stays off the main actor. Written
//    as a closure inside main-actor code, the callback compiles and then stops the app the first time the tap's
//    thread calls it (Swift checks the thread of a closure handed to a C API).
//  - Decide stays @Sendable. Without it, a closure made in main-actor code counts as main-actor code and is run
//    on the tap's thread with no check at all.
import CoreGraphics
import Foundation
import os

public final class KeyEventTap: @unchecked Sendable {
    /// Is this shortcut for the session right now? Asked on the tap's thread, at most once per hold of Command,
    /// with the session app's process and the shortcut's key. It must answer quickly and wait for nothing.
    public typealias Decide = @Sendable (_ client: pid_t, _ keyCode: UInt16) -> Bool

    /// Where the tap sits. The earliest point comes first: only there is it certain to see a shortcut before macOS
    /// acts on it. (Apple's reference keeps that point for root, but an app with the Accessibility permission is
    /// given it; the login session is what is left if macOS ever refuses.)
    public enum Placement: String, Sendable, CaseIterable {
        case system = "where keyboard events enter the system"
        case session = "where keyboard events enter the login session"

        var location: CGEventTapLocation { self == .system ? .cghidEventTap : .cgSessionEventTap }
    }

    /// Stamped on every event this class posts, so the tap leaves them alone if it ever sees one again ("SpBtKeys").
    static let marker: Int64 = 0x5370_4274_4B65_7973

    private let decide: Decide
    private let lock = NSLock()
    // Everything below is guarded by `lock`.
    private var port: CFMachPort?
    private var placement: Placement?
    /// The tap thread's run loop, once it is serving the tap.
    private var loop: CFRunLoop?
    /// The session app the shortcuts go to. nil = the tap is switched off.
    private var target: pid_t?
    private var router = SessionKeyRouter()
    private var stopped = false
    /// When macOS itself last switched the tap off (seconds of uptime).
    private var switchOffs: [TimeInterval] = []

    public init(decide: @escaping Decide) { self.decide = decide }

    /// Creates the tap, switched off, and the thread that serves it, at the first of these places macOS allows.
    /// Returns where it sits, or nil when macOS refuses it (no Accessibility permission). A tap that was stopped
    /// is not started again: make a new one.
    public func start(at places: [Placement] = Placement.allCases) -> Placement? {
        lock.lock(); defer { lock.unlock() }
        if stopped { return nil }
        if let placement { return placement }
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
            | CGEventMask(1) << CGEventType.keyUp.rawValue
            | CGEventMask(1) << CGEventType.flagsChanged.rawValue
        // The callback uses this object for as long as the tap's thread runs; serve() gives it back.
        let me = Unmanaged.passRetained(self)
        for place in places {
            guard let tap = CGEvent.tapCreate(tap: place.location, place: .headInsertEventTap, options: .defaultTap,
                                              eventsOfInterest: mask, callback: keyEventTapCallback, userInfo: me.toOpaque()) else { continue }
            // A tap is created switched on. Off until its thread is serving it, or every key press would wait for it.
            CGEvent.tapEnable(tap: tap, enable: false)
            port = tap
            placement = place
            let thread = Thread { [self] in self.serve() }
            thread.name = "net.fm.speedybot.session-keys"
            thread.qualityOfService = .userInteractive
            thread.start()
            return place
        }
        me.release()
        return nil
    }

    /// The tap's thread: serves the tap until stop().
    private func serve() {
        lock.lock()
        if let port, !stopped {
            let source = CFMachPortCreateRunLoopSource(nil, port, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            loop = CFRunLoopGetCurrent()
            if target != nil { CGEvent.tapEnable(tap: port, enable: true) }   // activate() came first
            lock.unlock()
            CFRunLoopRun()
        } else {
            lock.unlock()
        }
        // The run loop has ended, so no callback is running or can start: give back what start() took for it.
        Unmanaged.passUnretained(self).release()
    }

    /// From now on the shortcuts go to this process (the session app in front). Safe to repeat.
    public func activate(pid: pid_t, shortcuts: [SystemShortcut]) {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, let port else { return }
        router.shortcuts = shortcuts
        guard target != pid else { return }
        // It was off, or a different session app came forward.
        if let old = target { release(router.reset(), in: old) }
        target = pid
        switchOffs = []
        if loop != nil { CGEvent.tapEnable(tap: port, enable: true) }   // before that, serve() switches it on
    }

    /// Every key goes to this Mac again.
    public func deactivate() {
        lock.lock(); defer { lock.unlock() }
        switchOff()
    }

    /// Removes the tap for good.
    public func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        switchOff()
        let port = self.port, loop = self.loop
        lock.unlock()
        if let loop {
            // Asked from inside the run loop: CFRunLoopStop from here is ignored by a run loop that has not begun
            // to run yet, and the thread would then wait forever.
            CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
            CFRunLoopWakeUp(loop)
        }
        if let port { CFMachPortInvalidate(port) }
    }

    /// Call with the lock held.
    private func switchOff() {
        guard let old = target else { return }
        target = nil
        // Switched off before anything else: a tap that is on but not answered drops key presses.
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        release(router.reset(), in: old)
    }

    /// Lets go, in the session app, of keys whose press went there and whose release no longer will.
    /// Call with the lock held.
    private func release(_ keys: [UInt16], in pid: pid_t) {
        guard !keys.isEmpty else { return }
        let source = CGEventSource(stateID: .privateState)
        for key in keys {
            guard let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: false) else { continue }
            up.flags = []
            up.setIntegerValueField(.eventSourceUserData, value: Self.marker)
            up.postToPid(pid)
        }
    }

    /// One event from the tap. True when it was taken out of the stream (and posted to the session app instead).
    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let kind: SessionKeyRouter.Kind
        switch type {
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flagsChanged
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            switchedOffByTheSystem(timeout: type == .tapDisabledByTimeout)
            return false
        default: return false
        }
        // What this class posted itself is never looked at twice.
        guard event.getIntegerValueField(.eventSourceUserData) != Self.marker else { return false }
        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags.rawValue
        lock.lock(); defer { lock.unlock() }
        guard let pid = target else { return false }
        let decide = self.decide
        guard router.handle(kind, keyCode: keyCode, flags: flags, decide: { decide(pid, keyCode) }) == .redirect else { return false }
        // macOS does not pass on a key event that is marked as a repeat, so a held key arrives as presses.
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        event.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        // Posted with the lock held, so a release from deactivate() can never overtake this press.
        event.postToPid(pid)
        return true
    }

    /// macOS switched the tap off itself: the callback answered too slowly, or the system wanted the keyboard.
    private func switchedOffByTheSystem(timeout: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, let port, let pid = target else { return }
        release(router.reset(), in: pid)   // key events were missed meanwhile: nothing counts as held any more
        let why = timeout ? "it answered too slowly" : "user input"
        let now = ProcessInfo.processInfo.systemUptime
        switchOffs = switchOffs.filter { now - $0 < 60 } + [now]
        guard switchOffs.count < 3 else {
            // Something keeps getting in its way. The keyboard is left alone until a session app is next brought
            // forward (activate() after a deactivate() starts afresh).
            SpeedyShared.log.error("session shortcuts: macOS switched the key tap off three times in a minute (\(why, privacy: .public)); left off until a session is brought forward again")
            return
        }
        CGEvent.tapEnable(tap: port, enable: true)
        SpeedyShared.log.notice("session shortcuts: macOS switched the key tap off (\(why, privacy: .public)); switched on again")
    }
}

/// The C callback of the tap. Returning the event passes it on; returning nil takes it out of the stream.
private func keyEventTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                 userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let userInfo, Unmanaged<KeyEventTap>.fromOpaque(userInfo).takeUnretainedValue().handle(type, event) { return nil }
    return Unmanaged.passUnretained(event)
}
