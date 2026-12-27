#if os(macOS)
import Darwin
import Foundation
import GuiportCore
import os

/// The root helper. Holds the password, unlocks on request, and keeps the Mac
/// unlocked only while the requesting daemon's socket stays open. Closing the
/// Screen Sharing connection, or this process ending, makes macOS lock.
public final class UnlockHelperServer: @unchecked Sendable {
    public struct Timing: Sendable {
        /// From the last key to the unlocked desktop.
        public var unlock: TimeInterval = 8
        /// From the unlocked desktop to the daemon's `guarded`.
        public var guarded: TimeInterval = 3
        public var idleClient: TimeInterval = 5
        /// Longer than any guard may run, so only a stuck client reaches it.
        public var hold: TimeInterval = TimeInterval(GuardConfig.maxMaxMinutes * 60 + 300)
        public init() {}
    }

    private let root: UnlockRoot
    private let checks: UnlockChecks
    private let connector: UnlockConnecting
    private let timing: Timing
    private let log = Logger(subsystem: UnlockHelperPlist.label, category: "unlock")
    private let stateLock = NSLock()
    private var active = false

    public init(root: UnlockRoot = UnlockRoot(), checks: UnlockChecks = .real, connector: UnlockConnecting,
                timing: Timing = Timing()) {
        self.root = root; self.checks = checks; self.connector = connector; self.timing = timing
    }

    // MARK: - Listening

    /// Returns only on a setup error; launchd then starts the helper again.
    public func run() throws {
        let config = try UnlockStorage.readConfig(root: root)
        try UnlockStorage.prepareSocketDirectory(root: root)
        let path = root.socket.path
        unlink(path)
        guard var address = UnlockSocket.address(path) else { throw UnlockStorageError.io("socket path too long") }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard listener >= 0, bound == 0, chmod(path, 0o600) == 0, chown(path, config.uid, gid_t.max) == 0,
              listen(listener, 8) == 0 else { throw UnlockStorageError.io("socket: \(errno)") }
        log.notice("ready for uid \(config.uid, privacy: .public)")
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { usleep(100_000); continue }
            let socket = UnlockSocket(fd: client)
            // One thread per client: a session can last hours, and others
            // must still get `status` and `unlock_busy`.
            Thread.detachNewThread { [self] in serve(socket) }
        }
    }

    /// One client, until it leaves. Public for tests.
    public func serve(_ client: UnlockSocket) {
        guard let config = try? UnlockStorage.readConfig(root: root) else { reply(client, .failure(.notSetUp)); return }
        guard client.peerUID == config.uid else { log.error("refused a client of another user"); return }
        while case .line(let line) = client.readLine(timeout: timing.idleClient) {
            switch UnlockWire.request(from: line) {
            case .status: reply(client, .status(enabled: config.enabled, active: isActive))
            case .unlock: unlock(for: client, config: config); return
            case .guarded, nil: reply(client, .failure(.failed)); return
            }
        }
    }

    private var isActive: Bool { stateLock.lock(); defer { stateLock.unlock() }; return active }
    private func begin() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        if active { return false }
        active = true
        return true
    }
    private func end() { stateLock.lock(); active = false; stateLock.unlock() }

    private func reply(_ client: UnlockSocket, _ reply: UnlockWire.Reply) {
        if case .failure(let failure) = reply { log.error("refused: \(failure.rawValue, privacy: .public)") }
        client.send(UnlockWire.encode(reply))
    }

    // MARK: - One unlock

    private func isLocked(for uid: UInt32) -> Bool {
        guard let console = checks.console() else { return false }
        return console.uid == uid && console.locked
    }

    private func refusal(_ config: UnlockConfig) -> UnlockWire.Failure? {
        guard config.enabled else { return UnlockStorage.hasCredential(root: root) ? .disabled : .notSetUp }
        guard let console = checks.console(), console.uid == config.uid else { return .notConsoleUser }
        guard console.locked else { return .notLocked }
        return checks.viewers() == 0 ? nil : .viewerConnected
    }

    private func unlock(for client: UnlockSocket, config: UnlockConfig) {
        guard begin() else { reply(client, .failure(.busy)); return }
        defer { end() }
        if let refusal = refusal(config) { reply(client, .failure(refusal)); return }
        log.notice("unlock requested")
        var connection: UnlockConnection?
        defer {
            connection?.close()
            if connection != nil { confirmLocked(uid: config.uid) }
        }
        do {
            let password = try UnlockStorage.readCredential(root: root)
            let opened = try connector.connect(user: config.user, password: password)
            connection = opened
            try opened.wake()
            // Signing in and waking take seconds: did somebody else connect?
            // This connection counts as one viewer.
            guard let viewers = checks.viewers(), viewers <= 1 else {
                log.error("another viewer connected; not typing")
                reply(client, .failure(.viewerConnected))
                return
            }
            try opened.typePasswordAndReturn(password, isLocked: { self.isLocked(for: config.uid) },
                                             isWanted: { client.peerIsOpen })
        } catch {
            if error as? UnlockError == .passwordRefused {
                // Never offer a refused password twice: macOS slows down and
                // finally blocks sign-in after repeated failures.
                UnlockStorage.forgetCredential(root: root)
            }
            log.error("failed: \(Self.describe(error), privacy: .public)")
            reply(client, .failure(Self.failure(for: error)))
            return
        }
        reply(client, .typed)
        let unlocked = waitForUnlock(uid: config.uid)
        // A typed password that did not unlock counts as a wrong one for macOS,
        // which slows down and finally blocks sign-in. So it counts here too,
        // whether or not anybody still waits for it.
        try? UnlockStorage.noteUnlock(succeeded: unlocked, root: root)
        guard unlocked, let opened = connection else {
            log.error("the Mac did not unlock")
            reply(client, .failure(.failed))
            return
        }
        guard case .line(let line) = client.readLine(timeout: timing.guarded), UnlockWire.request(from: line) == .guarded else {
            log.error("no cover after the unlock; locking")
            reply(client, .failure(.failed))
            return
        }
        reply(client, .holding)
        log.notice("unlocked and covered")
        hold(client: client, connection: opened, uid: config.uid)
        log.notice("session ended")
    }

    /// Waits also when the client has left: disconnecting before macOS has
    /// checked the password could lock first and unlock after.
    private func waitForUnlock(uid: UInt32) -> Bool {
        let deadline = Date().addingTimeInterval(timing.unlock)
        while Date() < deadline {
            if let console = checks.console(), console.uid == uid, !console.locked { return true }
            usleep(20_000)
        }
        return false
    }

    /// Until the daemon leaves, the connection drops or the Mac is locked.
    private func hold(client: UnlockSocket, connection: UnlockConnection, uid: UInt32) {
        let deadline = Date().addingTimeInterval(timing.hold)
        while Date() < deadline, connection.isAlive, !isLocked(for: uid) {
            guard client.readLine(timeout: 0.5) == .timeout else { return }
        }
    }

    /// The disconnect locks. Say so loudly in the log if it ever does not.
    private func confirmLocked(uid: UInt32) {
        for _ in 0..<50 {
            if isLocked(for: uid) { log.notice("locked"); return }
            usleep(100_000)
        }
        log.fault("the Mac is still unlocked after disconnecting")
    }

    private static func failure(for error: Error) -> UnlockWire.Failure {
        switch error as? UnlockError {
        case .screenSharingOff: return .screenSharingOff
        case .passwordRefused: return .passwordRefused
        case .notLocked: return .notLocked
        default: return .failed
        }
    }

    /// Only the kind of error, never its values.
    private static func describe(_ error: Error) -> String {
        if case .protocolFailure(let detail)? = error as? UnlockError { return "protocol: \(detail)" }
        return String(describing: type(of: error)) + "." + failure(for: error).rawValue
    }
}
#endif
