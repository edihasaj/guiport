#if os(macOS)
import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import GuiportCore
import IOKit.pwr_mgt

/// Daemon-side guard: feeds events to the pure `GuardMachine` and performs the
/// effects it returns (shield, event taps, power assertion, watchdog, lock).
///
/// Everything runs on the main thread. Use run-loop timers and
/// `MainThreadDispatch` here, never `DispatchQueue.main`: this process does not
/// drain that queue, so such a block would silently never run.
@MainActor
final class GuardController {
    static let shared = GuardController()

    private var machine = GuardMachine()
    private let shield = GuardShield()
    private var taps: [(port: CFMachPort, source: CFRunLoopSource)] = []
    private var lastTapReenableAt: TimeInterval?
    private var powerAssertion: IOPMAssertionID?
    private var activity: NSObjectProtocol?
    private var watchdog: Process?
    private var watchdogInput: FileHandle?
    private var deadlineTimer: Timer?
    private var keyTimer: Timer?
    private var keyDetectors: [CGEventSourceStateID: UnseenKeyDetector] = [:]
    private var lockTimer: Timer?
    private var lockAttempt = 0
    private var exitWhenReleased = false
    private var maxMinutes = GuardConfig.defaultMaxMinutes
    private var automatic = false
    private var lastTouch: TimeInterval?
    private lazy var unlocker = GuardUnlocker(
        startGuard: { [unowned self] in start(maxMinutes: maxMinutes, automatic: automatic) },
        helperLeft: { [unowned self] in if isActive { send(.stop(keepUnlocked: false)) } })

    private init() {
        // No queue: AppKit posts this on the main thread already.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil
        ) { _ in MainThreadDispatch.async { GuardController.shared.displaysChanged() } }
    }

    /// Guarded, or on the way to a verified lock.
    var isActive: Bool { machine.state != .idle }

    /// Monotonic seconds that keep counting while the Mac sleeps.
    private static func now() -> TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }

    private func send(_ event: GuardEvent) { apply(machine.handle(event, now: Self.now())) }

    // MARK: - Socket ops

    func handleOp(_ op: [String: Any]) -> [String: Any] {
        switch op["op"] as? String {
        case "guard_start":
            let minutes = (op["maxMinutes"] as? Int) ?? GuardConfig.defaultMaxMinutes
            let automatic = op["automatic"] as? Bool ?? false
            if op["unlock"] as? Bool == true, GuardSession.isLocked() { return unlock(maxMinutes: minutes, automatic: automatic) }
            // Another command has just opened the session, or a person has.
            return automatic ? status() : start(maxMinutes: minutes)
        case "guard_activity": noteActivity(); return status()
        case "guard_stop": return stop(keepUnlocked: (op["keepUnlocked"] as? Bool) ?? false)
        case "guard_status": return status()
        default: return ["ok": false, "code": "guard_unknown_op", "error": "unknown guard op"]
        }
    }

    func noteActivity() { if machine.state == .guarded { send(.activity) } }

    private func status() -> [String: Any] {
        var out: [String: Any] = ["ok": true, "guarded": machine.state == .guarded,
                                  "state": machine.state.rawValue, "locked": GuardSession.isLocked()]
        if let deadline = machine.deadline { out["seconds_left"] = max(0, Int(deadline - Self.now())) }
        if machine.idle != nil { out["automatic"] = true }
        // While a password field has focus, macOS may hide key presses from
        // the guard. See SECURITY.md.
        if isActive { out["secure_input"] = IsSecureEventInputEnabled() }
        switch unlocker.phase {
        case .idle: break
        case .unlocking: out["unlock"] = "unlocking"
        case .holding: out["unlock"] = "holding"
        case .failed(let code, let message): out["unlock"] = "failed"; out["unlock_code"] = code; out["unlock_error"] = message
        }
        return out
    }

    /// Answers at once; the client follows the progress with `guard_status`.
    private func unlock(maxMinutes: Int, automatic: Bool) -> [String: Any] {
        // Commands that run at the same time share one unlock.
        if unlocker.phase == .unlocking, automatic { return status() }
        guard !personPresent else {
            let failure = UnlockWire.Failure.personPresent
            return ["ok": false, "code": failure.rawValue, "error": failure.message]
        }
        // Check what can fail before unlocking anything.
        guard AXIsProcessTrusted() else {
            return ["ok": false, "code": "ax_not_trusted", "error": "Accessibility permission required for the guard event tap"]
        }
        guard (try? GuardConfig(maxMinutes: maxMinutes)) != nil else {
            return ["ok": false, "code": "guard_bad_max_minutes", "error": "--max-minutes must be between 1 and \(GuardConfig.maxMaxMinutes)"]
        }
        if let failure = unlocker.begin() { return ["ok": false, "code": failure.rawValue, "error": failure.message] }
        // Only now: a refused request must not change the unlock in progress.
        self.maxMinutes = maxMinutes
        self.automatic = automatic
        return status()
    }

    private var personPresent: Bool {
        // The hardware level: what Screen Sharing types is not counted there.
        let hardware = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown]
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
        return PersonPresence.blocksUnlock(sinceTouch: lastTouch.map { Self.now() - $0 }, sinceHardwareInput: hardware,
                                           sinceOwnInput: GuardEventTag.sinceLastTag)
    }

    private func start(maxMinutes: Int, automatic: Bool = false) -> [String: Any] {
        func failure(_ code: String, _ message: String) -> [String: Any] { ["ok": false, "code": code, "error": message] }
        if GuardSession.isLocked() { return failure("screen_locked", GuiportError.screenLocked().message) }
        guard AXIsProcessTrusted() else {
            return failure("ax_not_trusted", "Accessibility permission required for the guard event tap")
        }
        guard let config = try? GuardConfig(maxMinutes: maxMinutes, idle: automatic ? GuardConfig.automaticIdle : nil) else {
            return failure("guard_bad_max_minutes", "--max-minutes must be between 1 and \(GuardConfig.maxMaxMinutes)")
        }
        if machine.state == .guarded, machine.idle != nil, !automatic { send(.start(config)); return status() }
        guard !isActive else { return failure("guard_already_active", "a guard is already active") }
        // Set everything up first. If a part fails, undo it and refuse: the Mac
        // is then exactly as before, and a remote user is not locked out.
        lastTapReenableAt = nil
        let missing = !shield.cover() ? "cover every display" : !startTap() ? "refuse local input"
            : !spawnWatchdog() ? "start the watchdog" : nil
        if let missing {
            stopWatchdog(); stopTap(); shield.remove()
            return failure("guard_setup_failed", "could not \(missing); the Mac is not guarded")
        }
        acquirePower()
        send(.start(config))
        return status()
    }

    private func stop(keepUnlocked: Bool) -> [String: Any] {
        if machine.state == .idle, unlocker.isBusy { unlocker.end(); return status() }
        // A Mac that guiport unlocked is locked again in any case.
        let keepUnlocked = keepUnlocked && !unlocker.isBusy
        let effects = machine.handle(.stop(keepUnlocked: keepUnlocked), now: Self.now())
        if case .reject(let code, let message)? = effects.first { return ["ok": false, "code": code, "error": message] }
        apply(effects)
        return status()
    }

    /// SIGTERM/SIGINT: exit at once when idle, otherwise only after a verified
    /// lock. If launchd loses patience and kills us, the watchdog locks.
    func shutdown() {
        guard isActive else { exit(0) }
        exitWhenReleased = true
        send(.daemonSignal)
    }

    // MARK: - Effects

    private func apply(_ effects: [GuardEffect]) {
        for effect in effects {
            switch effect {
            case .hideShield: shield.remove()
            case .stopTap: stopTap()
            case .releasePowerAssertion: releasePower()
            case .stopWatchdogClean: stopWatchdog()
            case .lockNow(let reason):
                FileHandle.standardError.write(Data("[guiport] guard: locking (\(reason))\n".utf8))
                lockAttempt = 0
                unlocker.end() // macOS locks for this too: a second way to the same lock
                lockStep()
            case .reject: break
            }
        }
        // Not while unlocking: the guard is idle then, and letting go would
        // unlock the Mac without a cover.
        if !isActive, unlocker.phase == .holding { unlocker.end() }
        if !isActive, exitWhenReleased { exit(0) }
    }

    /// Request a lock and check it shortly after, until macOS reports it.
    private func lockStep() {
        guard machine.state == .locking else { return }
        if GuardSession.isLocked() { send(.sessionLocked); return }
        GuardLocker.requestLock(attempt: lockAttempt)
        lockAttempt += 1
        lockTimer?.invalidate()
        lockTimer = every(0.3, repeats: false) { $0.lockStep() }
    }

    private func displaysChanged() {
        guard isActive else { return }
        if !shield.cover() { send(.displayUncovered) }
    }

    private func every(_ interval: TimeInterval, repeats: Bool, _ work: @escaping @MainActor (GuardController) -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in
            MainActor.assumeIsolated { work(GuardController.shared) }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// Without it the display sleeps and macOS locks by itself, which is safe,
    /// so a failure here only shortens the guard.
    private func acquirePower() {
        guard powerAssertion == nil else { return }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "guiport guarded session" as CFString, &id)
        if result == kIOReturnSuccess { powerAssertion = id }
        // App Nap would delay the heartbeat of a process without visible work.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "guiport guarded session")
    }

    private func releasePower() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        if let id = powerAssertion { IOPMAssertionRelease(id) }
        powerAssertion = nil
    }

    // MARK: - Event tap

    private static let watchedEvents: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel, .tabletPointer, .tabletProximity,
        .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged,
    ]
    /// Trackpad gestures reach event taps too, but have no `CGEventType` name.
    private static let watchedGestures: [NSEvent.EventType] = [
        .gesture, .magnify, .swipe, .rotate, .smartMagnify, .quickLook, .pressure, .directTouch,
    ]

    /// Two taps: local devices enter at the HID level, but Screen Sharing posts
    /// its input at the session level, which a HID tap never sees.
    private func startTap() -> Bool {
        stopTap()
        let types = Self.watchedEvents.map { UInt64($0.rawValue) } + Self.watchedGestures.map { UInt64($0.rawValue) }
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1) }
        for location in [CGEventTapLocation.cghidEventTap, .cgSessionEventTap] {
            guard let tap = CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: .defaultTap,
                                              eventsOfInterest: mask, callback: guardTapCallback, userInfo: nil)
            else { return false }
            guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { CFMachPortInvalidate(tap); return false }
            taps.append((tap, source))
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        deadlineTimer = every(1, repeats: true) { $0.tick() }
        // Counting starts now, not at the first timer tick. Right after an unlock
        // the session count still gains the password's keys. The hardware count
        // never does, so a person at the keyboard is noticed at once.
        let now = Self.now()
        for level in Self.keyCounters {
            let system = Self.keyDownCount(level)
            let late = unlocker.phase == .unlocking && level != .hidSystemState
            keyDetectors[level] = UnseenKeyDetector(system: system, posted: GuardEventTag.keyDownCount, now: now,
                                                    lateUntil: late ? now + UnseenKeyDetector.unlockSettle : -.infinity)
        }
        keyTimer = every(0.1, repeats: true) { $0.checkForUnseenKeys() }
        return tapsEnabled
    }

    private var tapsEnabled: Bool { !taps.isEmpty && taps.allSatisfy { CGEvent.tapIsEnabled(tap: $0.port) } }

    /// Every second: prove to the watchdog that this thread is alive, notice a
    /// lock made by other means, check the tap and the time limit.
    private func tick() {
        sendToWatchdog(WatchdogProtocol.heartbeat)
        if GuardSession.isLocked() { send(.sessionLocked); return }
        if !tapsEnabled { recoverTap() }
        send(.tick(now: Self.now()))
    }

    private static let keyCounters: [CGEventSourceStateID] = [.hidSystemState, .combinedSessionState]
    private static func keyDownCount(_ level: CGEventSourceStateID) -> UInt32 {
        CGEventSource.counterForEventType(level, eventType: .keyDown)
    }

    private func checkForUnseenKeys() {
        guard machine.state == .guarded else { return }
        var unseen = false
        for level in Self.keyCounters {
            let system = Self.keyDownCount(level) // before guiport's own count
            if keyDetectors[level]?.check(system: system, posted: GuardEventTag.keyDownCount, now: Self.now()) == true { unseen = true }
        }
        guard unseen else { return }
        FileHandle.standardError.write(Data("[guiport] guard: key press hidden by secure input\n".utf8))
        touched()
    }

    private func touched() {
        if machine.state == .guarded { lastTouch = Self.now() }
        send(.foreignInput)
    }

    private func stopTap() {
        for (port, source) in taps {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        taps = []
        lockTimer?.invalidate(); lockTimer = nil
        deadlineTimer?.invalidate(); deadlineTimer = nil
        keyTimer?.invalidate(); keyTimer = nil
    }

    /// Turn the taps back on once. Failing, or a second loss within 5 seconds,
    /// means input can no longer be refused reliably. One stall turns off both
    /// taps and reports each, so a report that finds them on again is old news.
    private func recoverTap() {
        guard !taps.isEmpty, !tapsEnabled else { return }
        let now = Self.now()
        let repeated = lastTapReenableAt.map { now - $0 < 5 } ?? false
        lastTapReenableAt = now
        for (port, _) in taps { CGEvent.tapEnable(tap: port, enable: true) }
        send(.tapDisabled(reEnabled: !repeated && tapsEnabled))
    }

    /// Returns whether the event may continue to apps.
    fileprivate func allow(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            Self.afterCallback { $0.recoverTap() }
            return true
        }
        guard isActive else { return true }
        let descriptor = GuardEventDescriptor(tagged: GuardEventTag.isTagged(event), sourcePID: GuardEventTag.sourcePID(event),
                                              isPointerMove: type == .mouseMoved)
        switch classifyGuardEvent(descriptor, ownPID: getpid()) {
        case .passThrough: return true
        // Not counted as guiport's: macOS does not count a key press that the
        // hardware-level tap refuses (measured on macOS 27.3).
        case .swallow: return false
        case .swallowAndLock: break
        }
        Self.afterCallback {
            $0.logForeignInput(type: type, pid: descriptor.sourcePID)
            $0.touched()
        }
        return false
    }

    /// Lock from the run loop: a tap callback must return quickly or macOS
    /// disables the tap. The event itself is refused either way.
    private static func afterCallback(_ work: @escaping @MainActor (GuardController) -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated { work(GuardController.shared) }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// Says what caused the lock: the kind of event and who sent it. Never
    /// which key.
    private func logForeignInput(type: CGEventType, pid: Int32?) {
        guard machine.state == .guarded else { return }
        let source = pid.map { "pid \($0) \(NSRunningApplication(processIdentifier: $0)?.bundleIdentifier ?? "")" } ?? "hardware"
        FileHandle.standardError.write(Data("[guiport] guard: input type \(type.rawValue) from \(source)\n".utf8))
    }

    // MARK: - Watchdog

    private func spawnWatchdog() -> Bool {
        let pipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: SessionBridge.currentBinaryPathForSpawn())
        process.arguments = ["guard-watchdog"]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        // Called on a background thread.
        process.terminationHandler = { ended in
            let pid = ended.processIdentifier
            MainThreadDispatch.async {
                guard GuardController.shared.watchdog?.processIdentifier == pid else { return }
                GuardController.shared.send(.watchdogDied)
            }
        }
        guard (try? process.run()) != nil else { return false }
        watchdog = process
        watchdogInput = pipe.fileHandleForWriting
        // A stuck watchdog must not block or kill this process.
        let fd = pipe.fileHandleForWriting.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        return true
    }

    private func stopWatchdog() {
        watchdog = nil // first, so its exit is not taken for a death
        sendToWatchdog(WatchdogProtocol.stopMessage)
        try? watchdogInput?.close()
        watchdogInput = nil
    }

    private func sendToWatchdog(_ message: String) {
        guard let fd = watchdogInput?.fileDescriptor else { return }
        _ = message.withCString { write(fd, $0, strlen($0)) }
    }
}

/// The tap's run-loop source is on the main run loop, so this is the main thread.
private func guardTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                              userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    MainActor.assumeIsolated { GuardController.shared.allow(type: type, event: event) }
        ? Unmanaged.passUnretained(event) : nil
}
#endif
