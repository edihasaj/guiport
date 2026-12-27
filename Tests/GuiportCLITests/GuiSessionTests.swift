#if os(macOS)
import Darwin
import Foundation
import GuiportCore
import XCTest

@testable import GuiportMacAdapter

/// Pictures taken over SSH made macOS ask whether `sshd-session` may record the
/// screen, and that dialog blocked the Mac. The agent in the GUI session takes
/// them instead. A script stands in for guiport here.
final class GuiSessionTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.path + "/gui-session-\(UUID().uuidString)"
    private var script: String { folder + "/guiport" }
    override func setUpWithError() throws { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
    override func tearDown() { try? FileManager.default.removeItem(atPath: folder) }

    /// The helper built a window filter before it had connected to the window
    /// server, so macOS ended it and no window could be captured.
    func testTheCaptureHelperConnectsToTheWindowServer() throws {
        let out = try CLI.run(["capture-helper", "--check"])
        XCTAssertEqual(out.code, 0, out.stderr)
        XCTAssertTrue(out.stdout.contains("window server: connected"), out.stdout)
    }

    func testTheResultArrivesAsIfTheCommandRanHere() throws {
        try write("""
        echo "$@|$PWD|$GUIPORT_TEST|agent=$GUIPORT_AGENT_DAEMON|$GUIPORT_DISCLAIMED"; echo problem >&2; exit 7
        """)
        setenv("GUIPORT_TEST", "from the caller", 1)
        setenv("GUIPORT_AGENT_DAEMON", "1", 1)
        defer { unsetenv("GUIPORT_TEST"); unsetenv("GUIPORT_AGENT_DAEMON") }
        let run = try start(["stream", "--fps", "1"])
        XCTAssertEqual(try run.process.wait(), 7 << 8)
        let here = try XCTUnwrap(realpath(".", nil).map { String(cString: $0) })
        XCTAssertEqual(try run.output(), "stream --fps 1|\(here)|from the caller|agent=|1\n")
        XCTAssertEqual(try run.errors(), "problem\n")
    }

    /// An agent shell often stands in a worktree that has been removed.
    func testAPictureDoesNotNeedTheCallersFolder() throws {
        try write("pwd")
        let run = try start(["capture-helper"])
        XCTAssertEqual(try run.process.wait(), 0)
        XCTAssertEqual(try run.output(), "/\n")
    }

    func testTheAgentLimitsItsCaptures() {
        let count = SessionBridge.CaptureCount()
        for _ in 0..<SessionBridge.CaptureCount.limit { XCTAssertTrue(count.begin()) }
        XCTAssertFalse(count.begin())
        count.end()
        XCTAssertTrue(count.begin())
    }

    func testOnlyGuiportsOwnSettingsAreSent() {
        XCTAssertEqual(GuiSession.settings(in: ["GUIPORT_MEMORY_LIMIT_MB": "64", "GUIPORT_AGENT_DAEMON": "1", "SOME_API_KEY": "secret"]),
                       ["GUIPORT_MEMORY_LIMIT_MB": "64"])
    }

    /// The agent ignores these signals itself, and its children inherit that.
    func testASignalReachesTheCommand() throws {
        let before = signal(SIGINT, SIG_IGN)
        defer { signal(SIGINT, before) }
        try write("trap 'echo stopped; exit 3' INT; echo ready; while :; do sleep 0.05; done")
        let run = try start(["stream"])
        try run.waitForOutput("ready\n")
        run.process.signal(SIGINT)
        XCTAssertEqual(try run.process.wait(), 3 << 8)
        XCTAssertEqual(try run.output(), "ready\nstopped\n")
    }

    /// A killed caller or a lost SSH connection must not leave a stream behind.
    func testTheCommandEndsWithItsCaller() throws {
        try write("trap '' TERM; echo $$; while :; do sleep 0.05; done")
        let run = try start(["stream"])
        let pid = try XCTUnwrap(pid_t(try run.waitForOutput("\n").trimmingCharacters(in: .whitespacesAndNewlines)))
        guard case .agent(let connection) = run.process else { return XCTFail("not through the agent") }
        XCTAssertEqual(kill(pid, 0), 0)
        close(connection)
        XCTAssertEqual(run.served.wait(timeout: .now() + GuiSession.grace + 5), .success)
        XCTAssertEqual(kill(pid, 0), -1)
    }

    /// It used to look like a missing permission, which opened System Settings.
    func testACaptureThatCannotStartIsReported() throws {
        let run = try start(["capture-helper"])
        XCTAssertThrowsError(try run.process.wait()) {
            let error = $0 as? GuiportError
            XCTAssertEqual(error?.code, "agent_failed")
            XCTAssertEqual(error?.message, "the guiport agent could not start the capture: No such file or directory")
        }
        XCTAssertEqual(run.served.wait(timeout: .now() + 5), .success)
        for code in ["agent_failed", "agent_outdated", "bridge_no_reply", "daemon_socket"] {
            XCTAssertTrue(ScreenCapture.isGranted { throw GuiportError(code: code, message: "") }, code)
        }
        XCTAssertFalse(ScreenCapture.isGranted { throw GuiportError(code: "capture_refused", message: "") })
    }

    /// Without waiting, a restarting agent brought the dialog back.
    func testARestartingAgentIsWaitedFor() throws {
        var calls = 0
        let connection = try GuiSession.connect(dial: { calls += 1; return calls < 3 ? -1 : 42 }, isInstalled: true)
        XCTAssertEqual(connection, 42)
        XCTAssertNil(try GuiSession.connect(dial: { -1 }, isInstalled: false), "the caller starts it itself")
        XCTAssertThrowsError(try GuiSession.connect(dial: { -1 }, isInstalled: true, patience: 0.2)) {
            XCTAssertEqual(($0 as? GuiportError)?.code, "agent_failed")
        }
    }

    func testAStuckAgentDoesNotHoldUpItsCaller() throws {
        let (caller, agent) = try pair()
        defer { close(agent) }
        let started = Date()
        XCTAssertThrowsError(try CaptureProcess.agent(caller).wait(limit: 1)) {
            XCTAssertEqual(($0 as? GuiportError)?.code, "agent_failed")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testTheAgentRunsOnlyCaptures() throws {
        for arguments in [["click", "x"], ["agent-daemon"], ["--pretty", "type", "stream"], ["--pretty"], []] {
            XCTAssertFalse(GuiSession.allows(arguments), "\(arguments)")
            XCTAssertThrowsError(try start(arguments)) { XCTAssertEqual(($0 as? GuiportError)?.code, "daemon_parse") }
        }
        XCTAssertTrue(GuiSession.allows(["--pretty", "stream", "--fps", "5"]))
    }

    /// After `brew upgrade` the old agent keeps running until it is restarted.
    func testAnOldAgentIsReportedAndNotBypassed() throws {
        XCTAssertThrowsError(try answer(["ok": false, "code": "daemon_unknown_op", "error": "unknown op"])) {
            XCTAssertEqual(($0 as? GuiportError)?.code, "agent_outdated")
            XCTAssertEqual(($0 as? GuiportError)?.hint, "Run `guiport agent restart`, then retry.")
        }
        XCTAssertFalse(try answer(["ok": false, "code": "agent_not_installed"]), "the caller starts it itself")
        XCTAssertThrowsError(try answer(nil)) { XCTAssertEqual(($0 as? GuiportError)?.code, "bridge_no_reply") }
    }

    func testTheAgentStartsItsOwnInstalledApp() throws {
        let old = folder + "/Cellar/guiport/1.0.0/guiport.app/", new = folder + "/opt/guiport/guiport.app/"
        XCTAssertEqual(GuiSession.program(for: ["stream"], own: old + AppPrograms.main, recorder: { _ in nil }), old + AppPrograms.main)
        for file in [new + AppPrograms.main, new + AppPrograms.stream] {
            try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            XCTAssertTrue(FileManager.default.createFile(atPath: file, contents: nil, attributes: [.posixPermissions: 0o755]))
        }
        XCTAssertEqual(GuiSession.program(for: ["capture-helper"], own: old + AppPrograms.main, recorder: { _ in nil }), new + AppPrograms.main)
        XCTAssertTrue(GuiSession.program(for: ["stream"], own: old + AppPrograms.main, recorder: { _ in nil }).hasSuffix("/opt/guiport/guiport.app/" + AppPrograms.stream))
    }

    // MARK: - Both ends of a connection in this process

    private struct Run {
        let process: CaptureProcess, folder: String, served: DispatchSemaphore
        func output() throws -> String { try String(contentsOfFile: folder + "/out", encoding: .utf8) }
        func errors() throws -> String { try String(contentsOfFile: folder + "/err", encoding: .utf8) }
        @discardableResult func waitForOutput(_ text: String) throws -> String {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                let output = try output()
                if output.contains(text) { return output }
                usleep(20_000)
            }
            throw GuiportError(code: "test", message: "no output")
        }
    }

    private func write(_ body: String) throws {
        try "#!/bin/sh\n\(body)\n".write(toFile: script, atomically: true, encoding: .utf8)
        chmod(script, 0o755)
    }

    private func start(_ arguments: [String]) throws -> Run {
        let (caller, agent) = try pair(), served = DispatchSemaphore(value: 0), script = script
        Thread.detachNewThread {
            if let request = GuiSession.readLine(from: agent) { GuiSession.serve(request, over: agent) { _ in script } }
            close(agent)
            served.signal()
        }
        let files = ["/out", "/err"].map { open(folder + $0, O_CREAT | O_WRONLY | O_TRUNC, 0o600) }
        defer { for file in files { close(file) } }
        do {
            let isStarted = try GuiSession.start(arguments, output: files[0], error: files[1], over: caller)
            XCTAssertTrue(isStarted)
        } catch { close(caller); throw error }
        return Run(process: .agent(caller), folder: folder, served: served)
    }

    private func answer(_ reply: [String: Any]?) throws -> Bool {
        let (caller, agent) = try pair()
        defer { close(caller) }
        if let reply { XCTAssertTrue(GuiSession.send(reply, to: agent)) } else { shutdown(agent, SHUT_WR) }
        defer { close(agent) }
        return try GuiSession.start(["stream"], output: 1, error: 2, over: caller)
    }

    private func pair() throws -> (Int32, Int32) {
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw GuiportError(code: "test", message: "socketpair") }
        return (ends[0], ends[1])
    }
}
#endif
