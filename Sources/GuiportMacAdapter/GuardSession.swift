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

public enum LockedGate {
    /// Before any permission prompt (e.g. find-text must not open System
    /// Settings when the session is merely locked). Where the owner has set up
    /// unlocking, the daemon unlocks and covers the Mac first.
    public static func ensureUnlocked() throws {
        let locked = GuardSession.isLocked()
        if SessionBridge.isDaemon || !UnlockSession.isSetUp {
            if locked { throw GuiportError.screenLocked() }
        } else if locked {
            guard SessionBridge.isDaemonRunning() else { throw GuiportError.screenLocked() }
            _ = try UnlockSession.start(maxMinutes: GuardConfig.maxMaxMinutes, automatic: true)
        } else if UnlockSession.noteActivity()?["unlock"] as? String == "unlocking" {
            // Unlocked a moment ago for another command: wait for the cover.
            _ = try UnlockSession.start(maxMinutes: GuardConfig.maxMaxMinutes, automatic: true)
        }
    }
}

/// Client side of a guard on a locked Mac.
public enum UnlockSession {
    /// Only the configured user can open the helper's socket.
    static var isSetUp: Bool { access(UnlockRoot().socket.path, R_OK | W_OK) == 0 }

    /// Returns the guard status once the Mac is unlocked and covered.
    public static func start(maxMinutes: Int, automatic: Bool) throws -> [String: Any] {
        var reply = try SessionBridge.sendReturning(["op": "guard_start", "maxMinutes": maxMinutes, "unlock": true, "automatic": automatic])
        // A person has unlocked it since this command looked.
        if automatic, reply["locked"] as? Bool == false, reply["unlock"] as? String != "unlocking" { return reply }
        // The daemon gives up by itself before this does.
        let deadline = Date().addingTimeInterval(45)
        while reply["unlock"] as? String == "unlocking", Date() < deadline {
            usleep(100_000)
            reply = try SessionBridge.sendReturning(["op": "guard_status"])
        }
        SessionBridge.forgetGuardState()
        if reply["guarded"] as? Bool == true { return reply }
        throw GuiportError(code: (reply["unlock_code"] ?? reply["code"]) as? String ?? "unlock_failed",
                           message: (reply["unlock_error"] ?? reply["error"]) as? String ?? "the Mac could not be unlocked")
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var notedAt: TimeInterval = -.infinity

    /// Keeps an automatic session open; at most one message every 5 seconds.
    @discardableResult
    static func noteActivity() -> [String: Any]? {
        let now = ProcessInfo.processInfo.systemUptime
        let due = lock.withLock { () -> Bool in
            guard now - notedAt >= 5 else { return false }
            notedAt = now
            return true
        }
        return due ? try? SessionBridge.sendReturning(["op": "guard_activity"]) : nil
    }
}

/// Remembers across restarts when guiport last posted input: only the date of
/// an empty file, written at most once a second.
public struct OwnInputRecord {
    let path: String
    private var writtenAt: TimeInterval = -.infinity
    public init(path: String) { self.path = path }

    public mutating func note(uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard uptime - writtenAt >= 1 else { return }
        writtenAt = uptime
        let fd = open(path, O_CREAT | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        futimes(fd, nil)
        close(fd)
    }

    /// Seconds since the last note; `nil` when there is none.
    public func age() -> TimeInterval? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let written = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        return max(0, Date().timeIntervalSince1970 - written)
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
        noteOwnInput()
        if event?.type == .keyDown { countKeyDown() }
    }
    private static let countLock = NSLock()
    nonisolated(unsafe) private static var count: UInt32 = 0
    private static func countKeyDown() { countLock.withLock { count &+= 1 } }
    nonisolated(unsafe) private static var lastTag: TimeInterval?
    /// The file's date is the time of the last posted input. A daemon that
    /// starts again would otherwise take that input for a person's.
    nonisolated(unsafe) private static var record: OwnInputRecord?
    static func daemonStarted() {
        let file = OwnInputRecord(path: (SessionBridge.guiportDir as NSString).appendingPathComponent("last-input"))
        countLock.withLock {
            record = file
            lastTag = file.age().map { ProcessInfo.processInfo.systemUptime - $0 }
        }
    }
    private static func noteOwnInput() {
        countLock.withLock {
            lastTag = ProcessInfo.processInfo.systemUptime
            record?.note()
        }
    }
    /// Seconds since this process last posted input.
    static var sinceLastTag: TimeInterval? { countLock.withLock { lastTag }.map { ProcessInfo.processInfo.systemUptime - $0 } }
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
