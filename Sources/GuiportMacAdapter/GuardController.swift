#if os(macOS)
import AppKit
import CoreGraphics
import Foundation
import GuiportCore
import IOKit.pwr_mgt

/// Daemon-side guard: feeds events to the pure `GuardMachine` and performs the
/// effects it returns (shield, HID event tap, power assertion, watchdog, lock).
///
/// Everything runs on the main thread. Use run-loop timers and
/// `MainThreadDispatch` here, never `DispatchQueue.main`: this process does not
/// drain that queue, so such a block would silently never run.
@MainActor
final class GuardController {
    static let shared = GuardController()

    private var machine = GuardMachine()
    private let shield = GuardShield()
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var lastTapReenableAt: TimeInterval?
    private var powerAssertion: IOPMAssertionID?
    private var watchdog: Process?
    private var watchdogInput: FileHandle?
    private var deadlineTimer: Timer?
    private var lockTimer: Timer?
    private var lockAttempt = 0
    private var exitWhenReleased = false

    private init() {
        // No queue: AppKit posts this on the main thread already.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil
        ) { _ in MainThreadDispatch.async { GuardController.shared.displaysChanged() } }
    }

    /// Guarded, or on the way to a verified lock.
    var isActive: Bool { machine.state != .idle }

    private func send(_ event: GuardEvent) {
        apply(machine.handle(event, now: ProcessInfo.processInfo.systemUptime))
    }

    // MARK: - Socket ops

    func handleOp(_ op: [String: Any]) -> [String: Any] {
        switch op["op"] as? String {
        case "guard_start": return start(maxMinutes: (op["maxMinutes"] as? Int) ?? GuardConfig.defaultMaxMinutes)
        case "guard_stop": return stop(keepUnlocked: (op["keepUnlocked"] as? Bool) ?? false)
        case "guard_status": return status()
        default: return ["ok": false, "code": "guard_unknown_op", "error": "unknown guard op"]
        }
    }

    private func status() -> [String: Any] {
        var out: [String: Any] = ["ok": true, "guarded": machine.state == .guarded,
                                  "state": machine.state.rawValue, "locked": GuardSession.isLocked()]
        if let deadline = machine.deadline {
            out["seconds_left"] = max(0, Int(deadline - ProcessInfo.processInfo.systemUptime))
        }
        return out
    }

    private func start(maxMinutes: Int) -> [String: Any] {
        func failure(_ code: String, _ message: String) -> [String: Any] { ["ok": false, "code": code, "error": message] }
        if GuardSession.isLocked() { return failure("screen_locked", GuiportError.screenLocked().message) }
        guard AXIsProcessTrusted() else {
            return failure("ax_not_trusted", "Accessibility permission required for the guard event tap")
        }
        guard let config = try? GuardConfig(maxMinutes: maxMinutes) else {
            return failure("guard_bad_max_minutes", "--max-minutes must be between 1 and \(GuardConfig.maxMaxMinutes)")
        }
        let effects = machine.handle(.start(config), now: ProcessInfo.processInfo.systemUptime)
        if case .reject(let code, let message)? = effects.first { return failure(code, message) }
        lastTapReenableAt = nil
        apply(effects)
        // A cover, tap, assertion or watchdog that could not be set up has
        // already moved the machine to `locking`.
        guard machine.state == .guarded else {
            return failure("guard_setup_failed", "a protection could not be set up; the Mac is being locked instead")
        }
        return status()
    }

    private func stop(keepUnlocked: Bool) -> [String: Any] {
        let effects = machine.handle(.stop(keepUnlocked: keepUnlocked), now: ProcessInfo.processInfo.systemUptime)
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
            case .showShield: if !shield.cover() { send(.displayUncovered) }
            case .hideShield: shield.remove()
            case .startTap: if !startTap() { send(.tapDisabled(reEnabled: false)) }
            case .stopTap: stopTap()
            case .acquirePowerAssertion: acquirePower()
            case .releasePowerAssertion: releasePower()
            case .spawnWatchdog: if !spawnWatchdog() { send(.watchdogDied) }
            case .stopWatchdogClean: stopWatchdog()
            case .lockNow(let reason):
                FileHandle.standardError.write(Data("[guiport] guard: locking (\(reason))\n".utf8))
                lockAttempt = 0
                lockStep()
            case .reject: break
            }
        }
        if !isActive, exitWhenReleased { exit(0) }
    }

    /// Request a lock and check it shortly after, until macOS reports it.
    private func lockStep() {
        guard machine.state == .locking else { return }
        if GuardSession.isLocked() { send(.lockVerified); return }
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
    }

    private func releasePower() {
        if let id = powerAssertion { IOPMAssertionRelease(id) }
        powerAssertion = nil
    }

    // MARK: - Event tap

    private static let watchedEvents: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel, .tabletPointer, .tabletProximity,
        .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged,
    ]

    private func startTap() -> Bool {
        stopTap()
        let mask = Self.watchedEvents.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: guardTapCallback, userInfo: nil),
              let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return false }
        self.tap = tap
        tapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        deadlineTimer = every(1, repeats: true) { $0.tick() }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    /// Checks the time limit, and the tap itself in case it was turned off
    /// without a notification.
    private func tick() {
        if let tap, !CGEvent.tapIsEnabled(tap: tap) { recoverTap() }
        send(.tick(now: ProcessInfo.processInfo.systemUptime))
    }

    private func stopTap() {
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        tap = nil; tapSource = nil
        deadlineTimer?.invalidate(); deadlineTimer = nil
    }

    /// Turn the tap back on once. Failing, or a second loss within 5 seconds,
    /// means input can no longer be refused reliably.
    private func recoverTap() {
        guard let tap else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let repeated = lastTapReenableAt.map { now - $0 < 5 } ?? false
        lastTapReenableAt = now
        CGEvent.tapEnable(tap: tap, enable: true)
        send(.tapDisabled(reEnabled: !repeated && CGEvent.tapIsEnabled(tap: tap)))
    }

    /// Returns whether the event may continue to apps.
    fileprivate func allow(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { recoverTap(); return true }
        guard isActive else { return true }
        let descriptor = GuardEventDescriptor(tagged: GuardEventTag.isTagged(event), sourcePID: GuardEventTag.sourcePID(event))
        if classifyGuardEvent(descriptor, ownPID: getpid()) == .passThrough { return true }
        // Lock from the run loop: this callback must return quickly or macOS
        // disables the tap. The event is refused either way.
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated { GuardController.shared.send(.foreignInput) }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        return false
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
        return true
    }

    private func stopWatchdog() {
        watchdog = nil // first, so its exit is not taken for a death
        try? watchdogInput?.write(contentsOf: Data("STOP\n".utf8))
        try? watchdogInput?.close()
        watchdogInput = nil
    }
}

/// The tap's run-loop source is on the main run loop, so this is the main thread.
private func guardTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                              userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    MainActor.assumeIsolated { GuardController.shared.allow(type: type, event: event) }
        ? Unmanaged.passUnretained(event) : nil
}
#endif
