import CoreGraphics
import Darwin
import Foundation
import ImageIO
import GuiportCore

/// Takes each still picture in a short-lived guiport process.
///
/// macOS's capture service keeps one connection per app. A second guiport
/// process that connects cancels the first one's connection, and a process that
/// is still alive reconnects and cancels the second in turn. Captures then fail
/// or never return. So only one process connects at a time (`CaptureTurn`), and
/// it exits before the next one starts. Long-lived commands such as `serve`
/// never connect themselves.
public enum CaptureHelper {
    public enum Source: Equatable, Sendable {
        case display(CGDirectDisplayID), window(CGWindowID)
        var arguments: [String] {
            switch self {
            case .display(let id): return ["--display", String(id)]
            case .window(let id): return ["--window", String(id)]
            }
        }
    }

    public static let command = "capture-helper"
    static let refusedCode = "capture_refused"
    /// The helper gives up by itself after `helperLimit`; the caller stops it a
    /// little later in case it cannot even do that.
    static let helperLimit: TimeInterval = 5
    static let attempts = 3

    // MARK: - Caller

    static func capture(_ source: Source, scale: CGFloat) throws -> CGImage {
        try CaptureTurn.take {
            let inGuiSession = GuiSession.isNeeded, own = Bundle.main.executablePath
            // The agent chooses the program itself, see `GuiSession.program`.
            guard let program = inGuiSession ? program(at: own) : recorder(at: own) else {
                return try ScreenCapture.captureInProcess(source, scale: scale)
            }
            do {
                return try retrying {
                    var reply = try run(program, [command] + source.arguments + ["--scale", "\(scale)"],
                                        limit: helperLimit + 2, inGuiSession: inGuiSession)
                    return try image(from: &reply)
                }
            } catch let error as GuiportError where error.code == refusedCode && !Responsibility.isDisclaimed && !inGuiSession
                && CGPreflightScreenCaptureAccess() {
                // The terminal may record the screen, guiport itself may not.
                return try ScreenCapture.captureInProcess(source, scale: scale)
            }
        }
    }

    /// The program that records: guiport's copy in a fixed place if possible.
    static func recorder(at path: String?) -> String? {
        program(at: path).map { RecordingApp.program(for: $0) ?? $0 }
    }

    /// This program, or the installed one when Homebrew has replaced and removed
    /// the version that a running `serve` was started from. `nil` for tests.
    static func program(at path: String?) -> String? {
        guard let path = path.map(AppPrograms.forEverythingElse), (path as NSString).lastPathComponent == "guiport" else { return nil }
        return [path, installed(insteadOf: path)].compactMap { $0 }.first { access($0, X_OK) == 0 }
    }

    /// Call at launch. macOS reads the app's path and details on first use. After
    /// `brew upgrade` removed the app they are gone, and ImageIO then crashes.
    public static func rememberApp() {
        if let app = CFBundleGetMainBundle() { _ = CFBundleGetInfoDictionary(app) }
        _ = Bundle.main.executablePath
    }

    /// `<prefix>/Cellar/guiport/<version>/…` → `<prefix>/opt/guiport/…`
    static func installed(insteadOf path: String) -> String? {
        let parts = path.split(separator: "/")
        guard let cellar = parts.firstIndex(of: "Cellar"), parts.count > cellar + 3 else { return nil }
        return "/" + (parts[..<cellar] + ["opt", parts[cellar + 1]] + parts[(cellar + 3)...]).joined(separator: "/")
    }

    /// A live `stream` can still take the connection away, and an agent can
    /// restart. Another try gets it back.
    static func retrying<T>(attempts: Int = attempts, _ work: () throws -> T) throws -> T {
        for _ in 1..<attempts {
            do { return try work() } catch let error as GuiportError where [CaptureTurn.timeoutCode, refusedCode, "bridge_no_reply"].contains(error.code) {}
        }
        return try work()
    }

    /// Runs `program` as its own responsible process, so macOS checks guiport's
    /// permission and not the terminal's, and returns what it printed. With
    /// `inGuiSession` the agent runs it, if there is one.
    static func run(_ program: String, _ arguments: [String], limit: TimeInterval, inGuiSession: Bool = false) throws -> Data {
        func failed(_ number: Int32) -> GuiportError {
            GuiportError(code: "capture_failed", message: "could not start the capture helper: \(String(cString: strerror(number)))")
        }
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw failed(errno) }
        defer { for end in ends where end >= 0 { close(end) } }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }

        let nowhere = open("/dev/null", O_RDWR | O_CLOEXEC)
        defer { close(nowhere) }
        let process: CaptureProcess
        if inGuiSession, let agent = try GuiSession.start(arguments, output: ends[1], error: nowhere) {
            process = agent
        } else {
            if inGuiSession { GuiSession.warnAboutMissingAgent() }
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_adddup2(&actions, nowhere, 0)
            posix_spawn_file_actions_adddup2(&actions, ends[1], 1)
            posix_spawn_file_actions_adddup2(&actions, nowhere, 2)
            var pid: pid_t = 0
            let started = Responsibility.spawnDisclaimed(program, arguments, actions: &actions, pid: &pid)
            guard started == 0 else { throw failed(started) }
            process = .child(pid)
        }
        close(ends[1]); ends[1] = -1

        var output = Data(), buffer = [UInt8](repeating: 0, count: 1 << 18), finished = false
        let deadline = Date().addingTimeInterval(limit)
        while !finished {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { break }
            var waiting = pollfd(fd: ends[0], events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, Int32(left * 1000) + 1) > 0 else { continue }
            let count = read(ends[0], &buffer, buffer.count)
            if count > 0 { output.append(contentsOf: buffer[0..<count]) } else if count == 0 || errno != EINTR { finished = true }
        }
        // It has answered or is stuck. Either way it must be gone, with its
        // connection, before the next capture starts.
        if !finished { process.signal(SIGKILL) }
        _ = try process.wait(limit: Int(GuiSession.grace) + 3)
        guard finished else { throw CaptureTurn.noAnswer(after: limit) }
        return output
    }

    // MARK: - Reply: a TIFF and "I", or code, message, hint and "E"
    // The mark comes last: no second copy of a large picture, and it shows that
    // nothing is missing.

    static func reply(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, "public.tiff" as CFString, 1, nil) else {
            throw GuiportError(code: "capture_failed", message: "could not encode the picture")
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else {
            throw GuiportError(code: "capture_failed", message: "could not encode the picture")
        }
        data.append(Data("I".utf8))
        return data as Data
    }

    static func reply(_ error: Error) -> Data {
        let known = error as? GuiportError ?? GuiportError(
            code: refusedCode, message: "macOS refused the screen capture: \(error.localizedDescription)",
            hint: "Grant Screen Recording permission and retry.")
        let fields = [known.code, known.message, known.hint ?? ""]
        return ((try? JSONEncoder().encode(fields)) ?? Data()) + Data("E".utf8)
    }

    static func image(from reply: inout Data) throws -> CGImage {
        let mark = reply.popLast()
        if mark == UInt8(ascii: "I"), let source = CGImageSourceCreateWithData(reply as CFData, nil),
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) { return image }
        if mark == UInt8(ascii: "E"), let fields = try? JSONDecoder().decode([String].self, from: reply), fields.count == 3 {
            throw GuiportError(code: fields[0], message: fields[1], hint: fields[2].isEmpty ? nil : fields[2])
        }
        throw GuiportError(code: refusedCode, message: "the capture helper ended without a picture", hint: "Run the command again.")
    }

    // MARK: - Helper process

    /// Does everything before the picture that needs no permission, and returns
    /// where it runs. For tests: without a connection macOS ends the process here.
    public static func check() -> String {
        ScreenCapture.connectToWindowServer()
        var count: UInt32 = 0
        let result = CGGetDisplaysWithRect(CGRect(x: 0, y: 0, width: 100, height: 100), 0, nil, &count)
        return "window server: \(result == .success ? "connected" : "error \(result.rawValue)"), "
            + "gui session: \(SessionBridge.hasGraphicAccess ? "yes" : "no")"
    }

    /// Body of the hidden `capture-helper` command.
    public static func serveOnce(_ source: Source, scale: Double) {
        // A caller that is killed gives up its turn. Give up the connection too.
        let caller = DispatchSource.makeProcessSource(identifier: getppid(), eventMask: .exit, queue: .global())
        caller.setEventHandler { _exit(1) }
        caller.resume()
        if getppid() == 1 { _exit(1) }
        defer { caller.cancel() }
        let answer: Data
        do { answer = try reply(ScreenCapture.captureInProcess(source, scale: scale, timeout: helperLimit)) } catch { answer = reply(error) }
        answer.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = write(1, bytes.baseAddress! + sent, bytes.count - sent)
                if count > 0 { sent += count } else if errno != EINTR { break }
            }
        }
        // Not `exit`: a dropped connection can keep other threads busy forever.
        _exit(0)
    }
}
