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
        guard let program = Bundle.main.executablePath, (program as NSString).lastPathComponent == "guiport" else {
            return try CaptureTurn.take { try ScreenCapture.captureInProcess(source, scale: scale) }
        }
        return try CaptureTurn.take {
            try retrying {
                try image(from: run(program, [command] + source.arguments + ["--scale", "\(scale)"], limit: helperLimit + 2))
            }
        }
    }

    /// A live `stream` can still take the connection away. Another try gets it back.
    static func retrying<T>(attempts: Int = attempts, _ work: () throws -> T) throws -> T {
        for _ in 1..<attempts {
            do { return try work() } catch let error as GuiportError where [CaptureTurn.timeoutCode, refusedCode].contains(error.code) {}
        }
        return try work()
    }

    /// Runs `program` as its own responsible process, so macOS checks guiport's
    /// permission and not the terminal's, and returns what it printed.
    static func run(_ program: String, _ arguments: [String], limit: TimeInterval) throws -> Data {
        func failed(_ what: String) -> GuiportError {
            GuiportError(code: "capture_failed", message: "could not \(what) the capture helper: \(String(cString: strerror(errno)))")
        }
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw failed("connect to") }
        defer { for end in ends where end >= 0 { close(end) } }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, ends[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        guard let pid = Responsibility.spawnDisclaimed(program, arguments, actions: &actions) else { throw failed("start") }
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
        if !finished { kill(pid, SIGKILL) }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        guard finished else { throw CaptureTurn.noAnswer(after: limit) }
        return output
    }

    // MARK: - Reply: "I" and a TIFF, or "E" and code, message, hint

    static func reply(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, "public.tiff" as CFString, 1, nil) else {
            throw GuiportError(code: "capture_failed", message: "could not encode the picture")
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else {
            throw GuiportError(code: "capture_failed", message: "could not encode the picture")
        }
        return Data("I".utf8) + (data as Data)
    }

    static func reply(_ error: Error) -> Data {
        let known = error as? GuiportError ?? GuiportError(
            code: refusedCode, message: "macOS refused the screen capture: \(error.localizedDescription)",
            hint: "Grant Screen Recording permission and retry.")
        let fields = [known.code, known.message, known.hint ?? ""]
        return Data("E".utf8) + ((try? JSONEncoder().encode(fields)) ?? Data())
    }

    static func image(from reply: Data) throws -> CGImage {
        let body = Data(reply.dropFirst())
        if reply.first == UInt8(ascii: "I"), let source = CGImageSourceCreateWithData(body as CFData, nil),
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) { return image }
        if reply.first == UInt8(ascii: "E"), let fields = try? JSONDecoder().decode([String].self, from: body), fields.count == 3 {
            throw GuiportError(code: fields[0], message: fields[1], hint: fields[2].isEmpty ? nil : fields[2])
        }
        throw GuiportError(code: refusedCode, message: "the capture helper ended without a picture", hint: "Run the command again.")
    }

    // MARK: - Helper process

    /// Body of the hidden `capture-helper` command.
    public static func serveOnce(_ source: Source, scale: Double) {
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
