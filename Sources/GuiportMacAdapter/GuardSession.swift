#if os(macOS)
import CoreGraphics
import Foundation
import GuiportCore

/// Console-session lock probe (the only lock signal the daemon and CLI
/// both trust). `CGSSessionScreenIsLocked` in the current session dict.
public enum GuardSession {
    public static func isLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
    }
    public static func state() -> SessionState { isLocked() ? .locked : .unlocked }
}

enum LockedGate {
    /// Fail fast before any permission prompt (e.g. find-text must not open
    /// System Settings when the session is merely locked).
    static func ensureUnlocked() throws {
        if GuardSession.isLocked() { throw GuiportError.screenLocked() }
    }
}

/// One shared tag for every CGEvent guiport creates. Guard tap passes only
/// events carrying this tag (and, when reported, the daemon's pid). This is
/// NOT a security boundary against malicious code running as the user: the
/// constant is public and such code can tag its own events. See SECURITY.md.
public enum GuardEventTag {
    public static let userData: Int64 = 0x4755_4950_4F52_5401 // "GUIPORT\x01"
    /// Call directly before posting: key presses are counted here, so the guard
    /// can tell guiport's own from a person's (see `UnseenKeyDetector`).
    public static func tag(_ event: CGEvent?) {
        event?.setIntegerValueField(.eventSourceUserData, value: Self.userData)
        if event?.type == .keyDown { countKeyDown() }
    }
    private static let countLock = NSLock()
    nonisolated(unsafe) private static var count: UInt32 = 0
    private static func countKeyDown() { countLock.withLock { count &+= 1 } }
    static var keyDownCount: UInt32 { countLock.withLock { count } }
    public static func isTagged(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == Self.userData
    }
    /// Source pid when the OS reports one; 0 means "not reported".
    public static func sourcePID(_ event: CGEvent) -> Int32? {
        let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
        return pid == 0 ? nil : Int32(pid)
    }
}
#endif
