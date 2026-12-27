import CoreGraphics
import Darwin
import Foundation
import GuiportCore

/// Records the screen from inside the logged-in GUI session.
///
/// macOS asks "… is requesting to bypass the system private window picker" about
/// the program that started a capture. For a capture started over SSH that is
/// `sshd-session`, whatever guiport itself may do, and the dialog stays in front
/// of every app on that Mac. So a guiport without a GUI session lets the agent
/// (`guiport agent install`) start the capture, as it does with clicks and keys.
///
/// Only guiport's own capture commands run this way, always from the agent's own
/// app. The caller hands over its output files, so the result arrives as if the
/// command ran right here. A signal is one byte; a closed connection stops it.
enum GuiSession {
    static let operation = "capture_run"
    static let commands: Set<String> = [CaptureHelper.command, "stream"]
    static let outdatedCode = "agent_outdated"
    /// How long a stopped command may take to end by itself.
    static let grace: TimeInterval = 2

    /// Whether captures from this process must go through the agent.
    static var isNeeded: Bool { !SessionBridge.isDaemon && !SessionBridge.hasGraphicAccess }

    // MARK: - Caller

    /// Starts `guiport <arguments>` in the GUI session. `nil` when no agent is
    /// installed; the caller then has to start it itself.
    static func start(_ arguments: [String], output: Int32, error: Int32) throws -> CaptureProcess? {
        guard let connection = try connect() else { return nil }
        do {
            if try start(arguments, output: output, error: error, over: connection) { return .agent(connection) }
        } catch { close(connection); throw error }
        close(connection)
        return nil
    }

    /// An installed agent that does not answer is starting or broken. Going on
    /// without it would raise the dialog.
    static func connect(dial: () -> Int32 = SessionBridge.dial, isInstalled: Bool = isInstalled, patience: TimeInterval = 5) throws -> Int32? {
        let end = Date().addingTimeInterval(patience)
        while true {
            let connection = dial()
            if connection >= 0 { return connection }
            guard isInstalled else { return nil }
            guard Date() < end else {
                throw GuiportError(code: "agent_failed", message: "the guiport agent is installed but not running",
                                   hint: "Run `guiport agent restart`, then retry. Somebody must be logged in on that Mac.")
            }
            usleep(100_000)
        }
    }

    static var isInstalled: Bool {
        access((NSHomeDirectory() as NSString).appendingPathComponent("Library/LaunchAgents/com.edihasaj.guiport.agent.plist"), F_OK) == 0
    }

    /// For `doctor`: a tiny capture tells whether the agent does its part.
    static func state() -> AgentState {
        do {
            guard let connection = try connect() else {
                return AgentState(problem: GuiportError(code: "agent_not_installed", message: "not installed, macOS may ask before each capture",
                                                        hint: "Run `guiport agent install` once."))
            }
            close(connection)
            _ = try ScreenCapture.captureDisplay(CGMainDisplayID(), scale: 0.02)
        } catch let error as GuiportError where isAgentProblem(error) {
            return AgentState(problem: error)
        } catch {} // Another check reports it.
        return AgentState()
    }

    /// Says nothing about the picture or the permission.
    static func isAgentProblem(_ error: GuiportError) -> Bool {
        ["agent_", "bridge_", "daemon_"].contains { error.code.hasPrefix($0) }
    }

    static func start(_ arguments: [String], output: Int32, error: Int32, over connection: Int32) throws -> Bool {
        prepare(connection)
        let request: [String: Any] = ["op": operation, "arguments": arguments,
                                      "folder": FileManager.default.currentDirectoryPath,
                                      "settings": settings(in: ProcessInfo.processInfo.environment)]
        guard send(request, to: connection), let answer = readLine(from: connection) else {
            throw GuiportError(code: "bridge_no_reply", message: "the guiport agent did not answer",
                               hint: "Run `guiport agent restart`, then retry.")
        }
        guard answer["ok"] as? Bool == true else {
            switch answer["code"] as? String {
            case "agent_not_installed": return false
            case "daemon_unknown_op":
                throw GuiportError(code: outdatedCode, message: "the running guiport agent is older than this guiport",
                                   hint: "Run `guiport agent restart`, then retry.")
            default:
                throw GuiportError(code: answer["code"] as? String ?? "bridge_op_failed",
                                   message: answer["error"] as? String ?? "the guiport agent refused the capture")
            }
        }
        guard Descriptors.send([output, error], over: connection) else {
            throw GuiportError(code: "bridge_write", message: "could not hand the output to the guiport agent")
        }
        setTimeout(connection, 0)
        hasUsedAgent = true
        return true
    }

    /// Whether a capture of this process went through the agent. A daemon that a
    /// terminal started also answers, but takes no captures.
    nonisolated(unsafe) private(set) static var hasUsedAgent = false

    /// guiport's own settings. The rest of the caller's environment, which can
    /// hold keys and tokens, stays where it is.
    static func settings(in environment: [String: String]) -> [String: String] {
        // The command must not take itself for the agent.
        environment.filter { $0.key.hasPrefix("GUIPORT_") && !["GUIPORT_AGENT_DAEMON", "GUIPORT_DAEMON_AUTOSPAWN"].contains($0.key) }
    }

    nonisolated(unsafe) private static var hasWarned = false
    /// Without an agent the capture still works, but macOS may ask first.
    static func warnAboutMissingAgent() {
        guard !hasWarned else { return }
        hasWarned = true
        FileHandle.standardError.write(Data("""
        guiport: no agent is running in the GUI session, so macOS may ask on that Mac whether this \
        session may record the screen. Run `guiport agent install` once to avoid that.\n
        """.utf8))
    }

    // MARK: - Agent

    /// Whether the agent runs `arguments` for a caller.
    static func allows(_ arguments: [String]) -> Bool {
        Responsibility.subcommand(of: arguments).map(commands.contains) ?? false
    }

    /// The guiport that runs `arguments`: the installed one, also when Homebrew
    /// has replaced the version this agent was started from.
    static func program(for arguments: [String], own: String,
                        recorder: (String) -> String? = { RecordingApp.program(for: $0) }) -> String {
        let installed = CaptureHelper.installed(insteadOf: own).flatMap { access($0, X_OK) == 0 ? $0 : nil }
        let program = recorder(installed ?? own) ?? installed ?? own
        guard Responsibility.subcommand(of: arguments) == "stream" else { return program }
        return AppPrograms.forStreams(from: program) ?? program
    }

    /// Runs one request to its end and tells the caller how it ended.
    static func serve(_ request: [String: Any], over connection: Int32, program: ([String]) -> String) {
        prepare(connection)
        guard let arguments = request["arguments"] as? [String], allows(arguments),
              let folder = request["folder"] as? String, let settings = request["settings"] as? [String: String] else {
            _ = send(["ok": false, "code": "daemon_parse", "error": "not a capture command"], to: connection)
            return
        }
        guard send(["ok": true], to: connection), let files = Descriptors.receive(2, over: connection) else { return }
        // The agent's own folder is not the caller's.
        let own = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GUIPORT_") && !["PWD", "OLDPWD"].contains($0.key) }
        let environment = own.merging(Self.settings(in: settings)) { $1 }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Only a stream writes files by itself. A picture must not fail because
        // the caller's folder is gone or closed to the agent.
        let needsFolder = Responsibility.subcommand(of: arguments) != CaptureHelper.command
        posix_spawn_file_actions_addchdir_np(&actions, needsFolder ? folder : "/")
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, files[0], 1)
        posix_spawn_file_actions_adddup2(&actions, files[1], 2)
        var pid: pid_t = 0
        let started = Responsibility.spawnDisclaimed(program(arguments), arguments, environment: environment,
                                                     actions: &actions, isolated: true, pid: &pid)
        for file in files { close(file) }
        guard started == 0 else {
            let place = needsFolder ? " in \(folder)" : ""
            _ = send(["error": "the guiport agent could not start the capture\(place): \(String(cString: strerror(started)))"], to: connection)
            return
        }

        let child = Child(pid)
        let ended = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = send(["status": Int(child.wait())], to: connection)
            // Ends the read below, also when the caller keeps the connection.
            shutdown(connection, SHUT_RDWR)
            ended.signal()
        }
        setTimeout(connection, 0)
        var number: UInt8 = 0
        while true {
            let count = read(connection, &number, 1)
            if count == 1 { child.signal(Int32(number)) } else if count == 0 || errno != EINTR { break }
        }
        // It has ended, or nobody waits for it any more.
        child.signal(SIGTERM)
        if ended.wait(timeout: .now() + grace) == .timedOut {
            child.signal(SIGKILL)
            ended.wait()
        }
    }

    /// Never signals a process number that macOS has given to someone else.
    private final class Child: @unchecked Sendable {
        private let lock = NSLock(), pid: pid_t
        private var isGone = false
        init(_ pid: pid_t) { self.pid = pid }

        func signal(_ number: Int32) {
            lock.withLock { if !isGone { _ = kill(pid, number) } }
        }

        func wait() -> Int32 {
            // Wait without collecting it, so its number stays taken until `isGone`.
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
            return lock.withLock {
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1, errno == EINTR {}
                isGone = true
                return status
            }
        }
    }

    // MARK: - Messages: one JSON object per line

    static func send(_ message: [String: Any], to connection: Int32) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return false }
        data.append(0x0A)
        return data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = write(connection, bytes.baseAddress! + sent, bytes.count - sent)
                if count > 0 { sent += count } else if count == 0 || errno != EINTR { return false }
            }
            return true
        }
    }

    /// One byte at a time: nothing that follows the line may be lost.
    static func readLine(from connection: Int32) -> [String: Any]? {
        var line = Data(), byte: UInt8 = 0
        while line.count < 8192 {
            let count = read(connection, &byte, 1)
            if count == 1 {
                if byte == 0x0A { return try? JSONSerialization.jsonObject(with: line) as? [String: Any] }
                line.append(byte)
            } else if count == 0 || errno != EINTR { return nil }
        }
        return nil
    }

    /// The other side may be gone: a failed write is enough news, and nobody
    /// waits longer than this for an answer.
    private static func prepare(_ connection: Int32) {
        var yes: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        setTimeout(connection, 5)
    }

    static func setTimeout(_ connection: Int32, _ seconds: Int) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(connection, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
    }
}

/// A capture command that runs as a child of this process or of the agent.
enum CaptureProcess {
    case child(pid_t), agent(Int32)

    /// Safe in a signal handler.
    func signal(_ number: Int32) {
        switch self {
        case .child(let pid): kill(pid, number)
        case .agent(let connection):
            var byte = UInt8(truncatingIfNeeded: number)
            _ = write(connection, &byte, 1)
        }
    }

    /// Returns the wait status once it is gone. Call it exactly once. With a
    /// `limit` in seconds a stuck agent cannot hold up its caller.
    func wait(limit: Int = 0) throws -> Int32 {
        switch self {
        case .child(let pid):
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            return status
        case .agent(let connection):
            defer { close(connection) }
            GuiSession.setTimeout(connection, limit)
            let end = GuiSession.readLine(from: connection)
            if let status = end?["status"] as? Int { return Int32(truncatingIfNeeded: status) }
            // Without any news the agent stopped, and its commands with it.
            throw GuiportError(code: "agent_failed", message: end?["error"] as? String ?? "the guiport agent stopped during the capture",
                               hint: "Run `guiport agent restart`, then retry.")
        }
    }
}

/// Open files that travel over a Unix socket.
enum Descriptors {
    // CMSG_LEN, CMSG_SPACE and CMSG_DATA are C macros that Swift cannot use.
    private static let header = MemoryLayout<cmsghdr>.size
    private static func length(_ count: Int) -> Int { header + count * MemoryLayout<Int32>.size }

    static func send(_ files: [Int32], over connection: Int32) -> Bool {
        exchange(files.count, over: connection) { message, control in
            control.storeBytes(of: cmsghdr(cmsg_len: socklen_t(length(files.count)), cmsg_level: SOL_SOCKET,
                                           cmsg_type: SCM_RIGHTS), as: cmsghdr.self)
            for (index, file) in files.enumerated() {
                control.storeBytes(of: file, toByteOffset: length(index), as: Int32.self)
            }
            return sendmsg(connection, &message, 0) == 1
        }
    }

    /// Exactly `count` files, or `nil`.
    static func receive(_ count: Int, over connection: Int32) -> [Int32]? {
        var files: [Int32] = []
        let isComplete = exchange(count, over: connection) { message, control in
            guard recvmsg(connection, &message, 0) == 1, Int(message.msg_controllen) >= header else { return false }
            let info = control.load(as: cmsghdr.self)
            guard info.cmsg_level == SOL_SOCKET, info.cmsg_type == SCM_RIGHTS else { return false }
            let received = (min(Int(info.cmsg_len), length(count)) - header) / MemoryLayout<Int32>.size
            files = (0..<max(0, received)).map { control.load(fromByteOffset: length($0), as: Int32.self) }
            return files.count == count && message.msg_flags & MSG_CTRUNC == 0
        }
        for file in files { _ = fcntl(file, F_SETFD, FD_CLOEXEC) }
        if isComplete { return files }
        for file in files { close(file) }
        return nil
    }

    private static func exchange(_ count: Int, over connection: Int32,
                                 _ work: (inout msghdr, UnsafeMutableRawPointer) -> Bool) -> Bool {
        let space = length(count)
        let control = UnsafeMutableRawPointer.allocate(byteCount: space, alignment: MemoryLayout<cmsghdr>.alignment)
        defer { control.deallocate() }
        memset(control, 0, space)
        var byte: UInt8 = 0
        return withUnsafeMutablePointer(to: &byte) { byte in
            var part = iovec(iov_base: byte, iov_len: 1)
            return withUnsafeMutablePointer(to: &part) { part in
                var message = msghdr()
                message.msg_iov = part
                message.msg_iovlen = 1
                message.msg_control = control
                message.msg_controllen = socklen_t(space)
                return work(&message, control)
            }
        }
    }
}
