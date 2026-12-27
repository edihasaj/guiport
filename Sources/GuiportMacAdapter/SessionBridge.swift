import Foundation
import CoreGraphics
import GuiportCore

/// Bridges synthetic input from a non-GUI (Background) launchd session into the
/// logged-in Aqua session.
///
/// macOS posts CGEvents into the *caller's* security session. A coding agent
/// usually runs in a Background session (e.g. launched by a daemon, an SSH
/// shell, or a CI runner), so its clicks/keystrokes never reach the on-screen
/// foreground app — even though AX *reads* work fine from anywhere.
///
/// guiport solves this with a tiny daemon (`guiport agent-daemon`) that runs in
/// the Aqua session via a LaunchAgent. The CLI does all the AX work locally
/// (resolving the element, computing the click point — all read-only and
/// session-agnostic) and forwards only the final low-level event over a Unix
/// socket. The daemon, being in Aqua, posts it where it lands.
/// Thrown internally to short-circuit an overlay-only request to a plain "ok".
private struct EarlyOK: Error {}

public enum SessionBridge {
    /// Socket the Aqua daemon listens on and the Background CLI dials.
    public static let socketPath: String =
        (NSHomeDirectory() as NSString).appendingPathComponent(".guiport/agent.sock")

    /// True inside the daemon process itself — set via env so forwarded events
    /// execute locally instead of looping back out to the socket.
    static var isDaemon: Bool {
        ProcessInfo.processInfo.environment["GUIPORT_AGENT_DAEMON"] == "1"
    }

    /// Whether this process can post events that reach the screen. Cached: a
    /// process's session membership doesn't change over its lifetime.
    static let hasGraphicAccess: Bool = {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["managername"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return true } // fail open — assume direct works
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return out.trimmingCharacters(in: .whitespacesAndNewlines) == "Aqua"
    }()

    /// Forward input to the Aqua daemon when we lack graphic access and a daemon
    /// is listening. The daemon itself, and processes that already have graphic
    /// access (a Terminal in the Aqua session), post directly.
    static func shouldForward() -> Bool {
        if isDaemon { return false }
        // While guarded, only the daemon's own events pass the guard's tap, so
        // a CLI inside the GUI session must go through it as well.
        if hasGraphicAccess { return isGuardActive() }
        return FileManager.default.fileExists(atPath: socketPath)
    }

    /// Tell the Aqua overlay daemon that guiport just acted on screen, so it can
    /// show the glow. Best-effort and non-fatal: used by processes that post
    /// input *directly* (they have graphic access) and therefore don't forward a
    /// real op the daemon would otherwise see. No-op inside the daemon itself
    /// (it notes activity locally) to avoid dialling its own socket mid-request.
    ///
    /// On-demand: if no daemon is listening, spawn one **detached** in this GUI
    /// session (idle-exits later). No LaunchAgent / login item needed — the
    /// overlay only runs while guiport is actually driving the screen.
    public static func pingActivity(kind: String, point: CGPoint?) {
        if isDaemon { return }
        if shouldForward() { return } // the forwarded op already drives the overlay
        var payload: [String: Any] = ["op": "activity", "kind": kind]
        if let point { payload["x"] = Double(point.x); payload["y"] = Double(point.y) }
        // Delivered to a live daemon? Done. Otherwise spawn one for next time.
        if (try? send(payload)) != nil { return }
        spawnOverlayDaemonDetached()
    }

    /// Path of the running guiport binary, so a spawned daemon is the same build.
    /// Never the streaming copy: only `stream` runs from there.
    public static func currentBinaryPathForSpawn() -> String { currentBinaryPath() }
    private static func currentBinaryPath() -> String {
        if let p = Bundle.main.executableURL?.resolvingSymlinksInPath().path { return AppPrograms.forEverythingElse(from: p) }
        return URL(fileURLWithPath: CommandLine.arguments.first ?? "guiport")
            .resolvingSymlinksInPath().path
    }

    static var guiportDir: String { (socketPath as NSString).deletingLastPathComponent }
    static var logPath: String { (guiportDir as NSString).appendingPathComponent("agent.log") }

    /// Throttle repeat spawns while a freshly-launched daemon is still coming up.
    private static var lastSpawn = Date(timeIntervalSince1970: 0)

    /// Launch `guiport agent-daemon` detached in this session to host the overlay.
    /// Single-instance is enforced by the daemon itself (it bows out if another
    /// already owns the socket), so an occasional double-spawn is harmless.
    static func spawnOverlayDaemonDetached() {
        guard hasGraphicAccess, !isDaemon else { return } // can only draw from a GUI session
        if Date().timeIntervalSince(lastSpawn) < 3 { return }
        lastSpawn = Date()

        try? FileManager.default.createDirectory(
            atPath: guiportDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil)
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: currentBinaryPath())
        p.arguments = ["agent-daemon"]
        var env = ProcessInfo.processInfo.environment
        env["GUIPORT_DAEMON_AUTOSPAWN"] = "1"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = (try? FileHandle(forWritingTo: URL(fileURLWithPath: logPath))) ?? FileHandle.nullDevice
        try? p.run() // fire-and-forget; the daemon detaches itself (setsid) to outlive us
    }

    /// True when a daemon is currently accepting on the socket. A non-spawning
    /// probe (unlike `pingActivity`), used by `overlay status` — the socket file
    /// can linger after an idle-exit, so file existence alone isn't liveness.
    public static func isDaemonRunning() -> Bool {
        let fd = dial()
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    /// Connects to the daemon. Returns -1 when none answers.
    static func dial() -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        withUnsafeMutablePointer(to: &addr.sun_path) { raw in
            raw.withMemoryRebound(to: CChar.self, capacity: 104) { dst in
                for (i, b) in pathBytes.prefix(103).enumerated() { dst[i] = CChar(bitPattern: b) }
                dst[min(pathBytes.count, 103)] = 0
            }
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected == 0 { return fd }
        close(fd)
        return -1
    }

    /// Human-readable reason input can't be delivered, for error hints.
    static func unreachableHint() -> String {
        if FileManager.default.fileExists(atPath: socketPath) {
            return "the Aqua input agent socket exists but the daemon didn't respond — try `guiport agent restart`"
        }
        return "this process has no GUI session; install the Aqua input agent once with `guiport agent install`"
    }

    // MARK: - Client (Background CLI → daemon)

    /// Send one input op to the daemon and wait for its ack. Throws on a
    /// connection or op failure so callers surface a clear error.
    static func send(_ payload: [String: Any]) throws {
        let fd = dial()
        guard fd >= 0 else {
            throw GuiportError(code: "bridge_connect",
                               message: "Aqua input agent not reachable",
                               hint: unreachableHint())
        }
        defer { close(fd) }

        var data = try JSONSerialization.data(withJSONObject: payload)
        data.append(0x0A)
        try data.withUnsafeBytes { buf in
            var off = 0
            while off < data.count {
                let n = write(fd, buf.baseAddress!.advanced(by: off), data.count - off)
                if n <= 0 { throw GuiportError(code: "bridge_write", message: "agent socket write failed") }
                off += n
            }
        }

        var reply = [UInt8](repeating: 0, count: 8192)
        let n = read(fd, &reply, reply.count)
        if n > 0,
           let obj = try? JSONSerialization.jsonObject(with: Data(reply[0..<n])) as? [String: Any] {
            if let ok = obj["ok"] as? Bool, !ok {
                throw GuiportError(code: (obj["code"] as? String) ?? "bridge_op_failed",
                                   message: (obj["error"] as? String) ?? "agent op failed")
            }
        }
    }

    /// Like `send`, but returns the daemon's reply dictionary and preserves
    /// its error `code` (used by `guard start/stop/status`).
    public static func sendReturning(_ payload: [String: Any]) throws -> [String: Any] {
        let fd = dial()
        guard fd >= 0 else {
            throw GuiportError(code: "guard_daemon_unreachable",
                               message: "Aqua input agent not reachable", hint: unreachableHint())
        }
        defer { close(fd) }
        // A daemon that hangs must not hang every command with it.
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var data = try JSONSerialization.data(withJSONObject: payload)
        data.append(0x0A)
        try data.withUnsafeBytes { buf in
            var off = 0
            while off < data.count {
                let n = write(fd, buf.baseAddress!.advanced(by: off), data.count - off)
                if n <= 0 { throw GuiportError(code: "bridge_write", message: "agent socket write failed") }
                off += n
            }
        }
        var reply = [UInt8](repeating: 0, count: 8192)
        let n = read(fd, &reply, reply.count)
        guard n > 0, let obj = try? JSONSerialization.jsonObject(with: Data(reply[0..<n])) as? [String: Any] else {
            throw GuiportError(code: "bridge_no_reply", message: "agent gave no reply")
        }
        if let ok = obj["ok"] as? Bool, !ok {
            throw GuiportError(code: (obj["code"] as? String) ?? "bridge_op_failed",
                               message: (obj["error"] as? String) ?? "agent op failed")
        }
        return obj
    }

    private static nonisolated(unsafe) var guardActive: (value: Bool, at: TimeInterval)?

    /// Whether a guard is on, remembered briefly because one action asks
    /// several times. A stale "no" only makes the tap refuse an event.
    private static func isGuardActive() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if let known = guardActive, now - known.at < 0.5 { return known.value }
        guard FileManager.default.fileExists(atPath: socketPath) else { return false }
        let state = guardStatus()?["state"] as? String
        let value = state != nil && state != GuardState.idle.rawValue
        guardActive = (value, now)
        return value
    }

    static func forgetGuardState() { guardActive = nil }

    /// Guard status when a daemon answers; nil when it does not (status
    /// must still print, just report guarded=false).
    public static func guardStatus() -> [String: Any]? {
        try? sendReturning(["op": "guard_status"])
    }

    // MARK: - Server (Aqua daemon)

    /// Run the input daemon: bind the socket, accept one op per connection, and
    /// execute it locally (this process is in Aqua, so events land). Blocks.
    @MainActor
    public static func runDaemon() throws {
        GuardEventTag.daemonStarted()
        // When guiport auto-spawned us (no LaunchAgent), detach from the parent
        // CLI's process group + controlling terminal so we outlive it, and ignore
        // the SIGHUP its exit would otherwise send. The Aqua (Mach bootstrap /
        // audit) session is inherited and unaffected by setsid, so we can still
        // draw. LaunchAgent-started daemons don't set this and are unchanged.
        let autospawn = ProcessInfo.processInfo.environment["GUIPORT_DAEMON_AUTOSPAWN"] == "1"
        if autospawn {
            setsid()
            signal(SIGHUP, SIG_IGN)
        }

        // Single instance: hold an exclusive lock for our lifetime. If another
        // daemon already holds it (or is mid-startup), bow out cleanly — this
        // also closes the race where two auto-spawns unlink each other's socket.
        try? FileManager.default.createDirectory(
            atPath: guiportDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let lockFD = open((guiportDir as NSString).appendingPathComponent("agent.lock"),
                          O_CREAT | O_RDWR, 0o600)
        if lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            FileHandle.standardError.write(Data("[guiport] agent-daemon: another instance is live; exiting\n".utf8))
            exit(0)
        }
        // Intentionally keep `lockFD` open for the process lifetime (never closed).

        // Register for Accessibility so the daemon binary appears in System
        // Settings → Privacy → Accessibility and the user can grant it. The
        // daemon needs its OWN grant: launchd is its parent, so it can't
        // inherit AX from a granted terminal the way a foreground CLI does.
        // (A Developer-ID-signed build keeps this grant stable across upgrades.)
        let trusted = AXBridge.promptAccessibilityIfNeeded()
        FileHandle.standardError.write(Data("[guiport] agent-daemon accessibility trusted: \(trusted)\n".utf8))

        let dir = (socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw GuiportError(code: "daemon_socket", message: "socket() failed") }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        withUnsafeMutablePointer(to: &addr.sun_path) { raw in
            raw.withMemoryRebound(to: CChar.self, capacity: 104) { dst in
                for (i, b) in pathBytes.prefix(103).enumerated() { dst[i] = CChar(bitPattern: b) }
                dst[min(pathBytes.count, 103)] = 0
            }
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            close(fd)
            throw GuiportError(code: "daemon_bind", message: "could not bind \(socketPath) (errno \(errno))")
        }
        chmod(socketPath, 0o600)
        guard listen(fd, 16) == 0 else {
            close(fd)
            throw GuiportError(code: "daemon_listen", message: "listen() failed")
        }

        FileHandle.standardError.write(Data("[guiport] agent-daemon listening on \(socketPath)\n".utf8))

        // A client that leaves before its answer must not end the daemon: that
        // would also lock a Mac that an agent is using.
        signal(SIGPIPE, SIG_IGN)

        // Clear any stale Stop signal left by a previous run/crash so the daemon
        // starts in a clean, actionable state.
        Cancellation.clear()

        // The socket accept loop moves to a background thread so the main thread
        // can host AppKit for the on-screen overlay (glow border, cursor halo,
        // Stop pill). Overlay updates are marshalled back to main.
        let acceptThread = Thread {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    // Out of files, for example: trying again at once would keep
                    // guard and unlock requests waiting.
                    if errno != EINTR { usleep(50_000) }
                    continue
                }
                // One slow action must not delay guard and status requests.
                DispatchQueue.global(qos: .userInteractive).async {
                    autoreleasepool { handleClient(client) }
                    close(client)
                }
            }
        }
        acceptThread.name = "com.edihasaj.guiport.daemon.accept"
        acceptThread.stackSize = 1 << 20
        acceptThread.start()

        // Fail closed on termination signals: lock first when guarded, then exit.
        // The sources live on a global queue because this process never drains
        // the main dispatch queue (see MainThreadDispatch).
        signalSources = [SIGTERM, SIGINT].map { sig in
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInitiated))
            source.setEventHandler { MainThreadDispatch.async { GuardController.shared.shutdown() } }
            source.resume()
            return source
        }

        OverlayHost.runMain(autospawn: autospawn)  // blocks forever, running the AppKit event loop
    }

    private static let inputLock = NSLock()
    private static nonisolated(unsafe) var signalSources: [DispatchSourceSignal] = []

    /// Run `work` on the main run loop and block until it returns. The
    /// daemon's AppKit loop pumps CFRunLoop, not DispatchQueue.main, so
    /// schedule on the CFRunLoop directly (same approach as MainThreadDispatch).
    private static func onMain<T>(_ work: @escaping @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated(work) }
        let box = ResultBox<T>()
        let sem = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            box.value = MainActor.assumeIsolated(work)
            sem.signal()
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        sem.wait()
        guard let v = box.value else { fatalError("main dispatch produced no value") }
        return v
    }

    private final class ResultBox<T>: @unchecked Sendable { var value: T? }

    /// Each capture keeps files and threads of the daemon until it ends.
    final class CaptureCount: @unchecked Sendable {
        static let limit = 24
        private let lock = NSLock()
        private var running = 0
        func begin() -> Bool { lock.withLock { running < Self.limit ? { running += 1; return true }() : false } }
        func end() { lock.withLock { running -= 1 } }
    }
    private static let captures = CaptureCount()

    /// A stream runs for as long as its caller wants, so it gets its own thread
    /// and connection.
    private static func serveCapture(_ op: [String: Any], _ client: Int32) throws {
        // Started by a terminal's guiport, it counts as that terminal and may
        // end when idle. Only the installed agent belongs to guiport itself.
        guard ProcessInfo.processInfo.environment["GUIPORT_DAEMON_AUTOSPAWN"] != "1" else {
            throw GuiportError(code: "agent_not_installed", message: "the guiport agent is not installed")
        }
        guard captures.begin() else {
            throw GuiportError(code: "agent_busy", message: "the guiport agent already runs \(CaptureCount.limit) captures",
                               hint: "Stop a stream, then retry.")
        }
        let connection = fcntl(client, F_DUPFD_CLOEXEC, 0), own = currentBinaryPath()
        guard connection >= 0 else {
            captures.end()
            throw GuiportError(code: "daemon_socket", message: "no free file descriptor")
        }
        Thread.detachNewThread {
            defer { captures.end() }
            GuiSession.serve(op, over: connection) { GuiSession.program(for: $0, own: own) }
            close(connection)
        }
    }

    private static func handleClient(_ client: Int32) {
        // A stalled or malformed local client must not monopolize the daemon
        // or send an unlimited request. Synthetic input payloads are small.
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        var buf = [UInt8](repeating: 0, count: 8192)
        var collected = [UInt8]()
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return }
            var timeout = timeval(tv_sec: Int(remaining),
                                  tv_usec: max(1, Int32((remaining - floor(remaining)) * 1_000_000)))
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let n = read(client, &buf, buf.count)
            if n <= 0 { break }
            guard collected.count + n <= 1_048_576 else { return }
            collected.append(contentsOf: buf[0..<n])
            if buf[0..<n].contains(0x0A) { break }
        }
        guard ProcessInfo.processInfo.systemUptime < deadline else { return }
        guard let nl = collected.firstIndex(of: 0x0A) else { return }
        let line = Data(collected[0..<nl])
        var reply: [String: Any] = ["ok": true]
        do {
            guard let op = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                throw GuiportError(code: "daemon_parse", message: "bad request")
            }
            let operation = (op["op"] as? String) ?? "activity"
            if operation == GuiSession.operation {
                try serveCapture(op, client)
                return
            }
            if operation.hasPrefix("guard_") {
                // The guard counts key presses from its start, so guiport must
                // not be halfway through typing then.
                let starting = operation == "guard_start"
                if starting, !inputLock.lock(before: Date().addingTimeInterval(2)) {
                    throw GuiportError(code: "guard_busy", message: "guiport is still typing; try again when it is done")
                }
                if starting { usleep(50_000) } // let macOS count the last key
                reply = Self.onMain { GuardController.shared.handleOp(op) }
                if starting { inputLock.unlock() }
                // reply already carries ok/code/error; skip overlay/input below.
                if var out = try? JSONSerialization.data(withJSONObject: reply) {
                    out.append(0x0A)
                    out.withUnsafeBytes { _ = write(client, $0.baseAddress, out.count) }
                }
                return
            }
            // Input into a locked session would be lost, so fail fast. Overlay
            // pings are harmless and must not look like a dead daemon.
            if operation != "activity" { try LockedGate.ensureUnlocked() }
            // Drive the on-screen overlay from every request (forwarded input and
            // bare activity pings alike) so the glow tracks what guiport is doing.
            // Suppressed while guarded: the shield replaces the amber overlay.
            let kind = (op["kind"] as? String) ?? operation
            let point: CGPoint? = {
                if let x = op["x"] as? Double, let y = op["y"] as? Double { return CGPoint(x: x, y: y) }
                return nil
            }()
            OverlayHost.noteActivity(kind: kind, point: point)
            Self.onMain { GuardController.shared.noteActivity() }

            // An "activity" op is overlay-only — no input to post.
            if operation == "activity" { throw EarlyOK() }

            // Honour a Stop that landed between forwarding and execution.
            try Cancellation.throwIfCancelled()
            // Input itself stays strictly one action at a time.
            inputLock.lock()
            defer { inputLock.unlock() }
            try Input.executeForwardedOp(op)
        } catch is EarlyOK {
            // overlay-only op; reply ok
        } catch let e as GuiportError {
            reply = ["ok": false, "code": e.code, "error": e.message]
        } catch {
            reply = ["ok": false, "error": "\(error)"]
        }
        if var out = try? JSONSerialization.data(withJSONObject: reply) {
            out.append(0x0A)
            out.withUnsafeBytes { _ = write(client, $0.baseAddress, out.count) }
        }
    }
}
