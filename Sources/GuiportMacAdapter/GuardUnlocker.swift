#if os(macOS)
import Foundation
import GuiportCore

/// Daemon side of `guard start --unlock`: asks the root helper to unlock,
/// covers the screen the moment macOS reports it, and keeps the helper's
/// socket open for as long as the guard runs. Closing it locks the Mac.
@MainActor
final class GuardUnlocker {
    enum Phase: Equatable { case idle, unlocking, holding, failed(code: String, message: String) }

    private(set) var phase: Phase = .idle
    private var socket: UnlockSocket?
    private var timer: Timer?
    private var deadline = Date.distantPast
    private let startGuard: () -> [String: Any]
    private let helperLeft: () -> Void

    /// `helperLeft`: the helper ended a session that was still guarded.
    init(startGuard: @escaping () -> [String: Any], helperLeft: @escaping () -> Void) {
        self.startGuard = startGuard; self.helperLeft = helperLeft
    }

    var isBusy: Bool { phase == .unlocking || phase == .holding }

    func begin(path: String = UnlockRoot().socket.path) -> UnlockWire.Failure? {
        guard !isBusy else { return .busy }
        guard let socket = UnlockSocket.connect(path: path) else { return .notSetUp }
        self.socket = socket
        phase = .unlocking
        // Longer than every step of the helper together.
        deadline = Date().addingTimeInterval(40)
        listen(to: socket)
        // Polling: the unlock notification arrives later than this.
        let timer = Timer(timeInterval: 0.01, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.poll() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        return nil
    }

    /// Lets go of the helper, which locks the Mac.
    func end() {
        timer?.invalidate(); timer = nil
        socket?.shutDown(); socket = nil
        if isBusy { phase = .idle }
    }

    private func fail(code: String, message: String) {
        // macOS locks when the helper disconnects. Ask as well, unless it was
        // a person who unlocked the Mac.
        if phase == .unlocking, !GuardSession.isLocked(), code != UnlockWire.Failure.notLocked.rawValue {
            Thread.detachNewThread { GuardLocker.lockBlocking(maxAttempts: 20) }
        }
        end()
        phase = .failed(code: code, message: message)
        FileHandle.standardError.write(Data("[guiport] unlock: \(code)\n".utf8))
    }

    private func poll() {
        guard phase == .unlocking else { return }
        guard Date() < deadline else { return fail(code: UnlockWire.Failure.failed.rawValue, message: "the unlock took too long") }
        guard !GuardSession.isLocked() else { return }
        let reply = startGuard()
        guard reply["guarded"] as? Bool == true else {
            return fail(code: reply["code"] as? String ?? "guard_setup_failed",
                        message: reply["error"] as? String ?? "the cover did not start; the Mac is locked again")
        }
        timer?.invalidate(); timer = nil
        phase = .holding
        socket?.send(UnlockWire.encode(.guarded))
    }

    /// The only reader of the socket. Its end means the helper let go.
    private func listen(to socket: UnlockSocket) {
        Thread.detachNewThread { [weak self] in
            socket.send(UnlockWire.encode(.unlock))
            while true {
                switch socket.readLine(timeout: 3600) {
                case .timeout: continue
                case .closed:
                    MainThreadDispatch.async { self?.closed(socket) }
                    return
                case .line(let line):
                    guard let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          reply["ok"] as? Bool == false else { continue }
                    let code = reply["code"] as? String ?? UnlockWire.Failure.failed.rawValue
                    let message = reply["error"] as? String ?? UnlockWire.Failure.failed.message
                    MainThreadDispatch.async { self?.refused(socket, code: code, message: message) }
                }
            }
        }
    }

    private func refused(_ socket: UnlockSocket, code: String, message: String) {
        guard self.socket === socket, isBusy else { return }
        let wasHolding = phase == .holding
        fail(code: code, message: message)
        if wasHolding { helperLeft() }
    }

    private func closed(_ socket: UnlockSocket) {
        refused(socket, code: UnlockWire.Failure.failed.rawValue, message: "the unlock helper ended the session")
    }
}
#endif
