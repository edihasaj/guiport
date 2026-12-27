import Foundation

/// Shared contract for `guiport unlock`. See `docs/unlock-design.md`.
public enum UnlockError: Error, Equatable, Sendable {
    case screenSharingOff
    case passwordRefused
    case unsupportedPassword
    case notLocked
    case cancelled
    case connectionLost
    case protocolFailure(String)
}

/// A signed-in Screen Sharing connection to this Mac. macOS locks the Mac when
/// it closes.
public protocol UnlockConnection: AnyObject {
    var isAlive: Bool { get }
    /// Wakes the lock screen without typing anything.
    func wake() throws
    /// Both are asked before every key. No longer locked: stops and throws
    /// `UnlockError.notLocked`. No longer wanted: also takes back what it typed,
    /// so the next password does not land behind it, and throws `.cancelled`.
    func typePasswordAndReturn(_ password: String, isLocked: () -> Bool, isWanted: () -> Bool) throws
    func close()
}

public protocol UnlockConnecting {
    func connect(user: String, password: String) throws -> UnlockConnection
}
