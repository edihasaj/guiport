#if os(macOS)
import Darwin
import Foundation
import GuiportCore

/// Lets guiport processes use macOS's capture service one after another; see
/// `CaptureHelper` for why. The lock is only politeness: after `patience` the
/// capture goes ahead, and macOS frees the lock of a process that dies.
final class CaptureTurn {
    /// Longer than all attempts of one capture together.
    static let patience: TimeInterval = 25
    private var fd: Int32

    init(path: String = SessionBridge.guiportDir + "/capture.lock", patience: TimeInterval = CaptureTurn.patience,
         unless stopped: () -> Bool = { false }) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        let end = Date().addingTimeInterval(patience)
        while flock(fd, LOCK_EX | LOCK_NB) != 0, Date() < end, !stopped() { usleep(20_000) }
    }

    func end() {
        if fd >= 0 { close(fd) }
        fd = -1
    }

    deinit { end() }

    static func take<T>(_ work: () throws -> T) rethrows -> T {
        let turn = CaptureTurn()
        defer { turn.end() }
        return try work()
    }

    // MARK: - No answer

    static let answerLimit: TimeInterval = 10
    static let timeoutCode = "capture_timeout"
    static func noAnswer(after limit: TimeInterval) -> GuiportError {
        GuiportError(code: timeoutCode, message: "macOS did not answer the screen capture within \(Int(limit)) seconds",
                     hint: "Run the command again.")
    }

    /// Fails when `work` takes longer than `limit` or the caller wants to stop.
    /// Not a task group: that would wait for a call that never returns.
    static func answered<T>(within limit: TimeInterval = answerLimit, unless stopped: (@Sendable () -> Bool)? = nil,
                            _ work: @escaping () async throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let answer = FirstAnswer(continuation)
            let work = UncheckedWork(run: work)
            Task.detached {
                do { answer.give(.success(try await work.run())) } catch { answer.give(.failure(error)) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + limit) { answer.give(.failure(noAnswer(after: limit))) }
            if let stopped { answer.watch(stopped) }
        }
    }

    private struct UncheckedWork<T>: @unchecked Sendable { let run: () async throws -> T }

    private final class FirstAnswer<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }
        /// Until there is an answer.
        func watch(_ stopped: @escaping @Sendable () -> Bool) {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                if stopped() { self.give(.failure(CancellationError())) } else if self.isWaiting { self.watch(stopped) }
            }
        }
        private var isWaiting: Bool { lock.lock(); defer { lock.unlock() }; return continuation != nil }
        func give(_ result: Result<T, Error>) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(with: result)
        }
    }
}
#endif
