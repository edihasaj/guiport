import Foundation

/// Shared contract for `guiport unlock`. See `docs/unlock-design.md`.
public enum UnlockError: Error, Equatable, Sendable {
    case screenSharingOff
    case passwordRefused
    case unsupportedPassword
    case notLocked
    case connectionLost
    case protocolFailure(String)
}

/// A signed-in Screen Sharing connection to this Mac. macOS locks the Mac when
/// it closes.
public protocol UnlockConnection: AnyObject {
    var isAlive: Bool { get }
    /// Wakes the lock screen without typing anything.
    func wake() throws
    /// `mayType` is asked before every character; `false` stops typing and
    /// throws `UnlockError.notLocked`.
    func typePasswordAndReturn(_ password: String, mayType: () -> Bool) throws
    func close()
}

public protocol UnlockConnecting {
    func connect(user: String, password: String) throws -> UnlockConnection
}
