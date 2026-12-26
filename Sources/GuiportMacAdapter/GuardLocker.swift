#if os(macOS)
import CoreGraphics
import Foundation
import GuiportCore

/// Real macOS lock. The request itself returns nothing useful, so callers must
/// verify with `GuardSession.isLocked()` and ask again until it is true.
public enum GuardLocker {
    /// Ask macOS to lock. `attempt` starts at 0; every second attempt uses the
    /// standard Control-Command-Q shortcut in case the private call is gone.
    public static func requestLock(attempt: Int) {
        if attempt % 2 == 1 || !lockScreenImmediate() { postLockShortcut() }
    }

    /// `SACLockScreenImmediate` is private, so it is looked up at run time.
    private static func lockScreenImmediate() -> Bool {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_NOW),
              let symbol = dlsym(handle, "SACLockScreenImmediate") else { return false }
        typealias LockFn = @convention(c) () -> Void
        unsafeBitCast(symbol, to: LockFn.self)()
        return true
    }

    private static func postLockShortcut() {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 12, keyDown: down) // Q
            event?.flags = [.maskControl, .maskCommand]
            GuardEventTag.tag(event)
            event?.post(tap: .cghidEventTap)
        }
    }

    /// Blocking lock for the watchdog, which has no run loop and no shield.
    /// Dependencies are injectable so tests never lock a real screen.
    @discardableResult
    public static func lockBlocking(
        maxAttempts: Int = 200,
        request: (Int) -> Void = { GuardLocker.requestLock(attempt: $0) },
        isLocked: () -> Bool = { GuardSession.isLocked() },
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) -> Bool {
        for attempt in 0..<maxAttempts {
            if isLocked() { return true }
            request(attempt)
            // About 5 minutes in total: fast at first, then patient.
            sleep(attempt < 40 ? 0.3 : 2)
        }
        return isLocked()
    }
}
#endif
