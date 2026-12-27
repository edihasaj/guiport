#if os(macOS)
import Foundation
import GuiportCore
import ScreenCaptureKit
import XCTest

@testable import GuiportMacAdapter

/// Two screenshots at once hung forever: macOS keeps one capture connection per
/// app, so each guiport process kept throwing the other one out.
final class CaptureTurnTests: XCTestCase {
    private let path = FileManager.default.temporaryDirectory.path + "/capture-turn-\(UUID().uuidString)/capture.lock"
    override func tearDown() { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }

    func testTheNextCaptureStartsWhenTheOneBeforeEnds() {
        let first = CaptureTurn(path: path)
        let waited = expectation(description: "second turn")
        let started = Date()
        Thread.detachNewThread { [path] in
            CaptureTurn(path: path, patience: 5).end()
            XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.25)
            waited.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.3)
        first.end()
        wait(for: [waited], timeout: 2)
    }

    func testAStuckCaptureDoesNotBlockOthersForever() {
        let stuck = CaptureTurn(path: path)
        defer { stuck.end() }
        let started = Date()
        CaptureTurn(path: path, patience: 0.2).end()
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testACaptureThatMacOSNeverAnswersFails() {
        XCTAssertThrowsError(try ScreenCapture.runBlocking(timeout: 0.2) { try await Task.sleep(for: .seconds(30)) }) {
            XCTAssertEqual(($0 as? GuiportError)?.code, "capture_timeout")
        }
    }

    func testAStreamThatMacOSNeverAnswersFails() async throws {
        let value = try await CaptureTurn.answered(within: 5) { 7 }
        XCTAssertEqual(value, 7)
        do {
            // Never resumed, like a dropped connection: cancelling does not end it.
            try await CaptureTurn.answered(within: 0.2) {
                _ = await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            }
            XCTFail("expected a timeout")
        } catch { XCTAssertEqual((error as? GuiportError)?.code, "capture_timeout") }
    }

    func testAStopRequestEndsTheWaitAtOnce() async {
        let started = Date()
        do {
            try await CaptureTurn.answered(within: 30, unless: { Date().timeIntervalSince(started) > 0.2 }) {
                _ = await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            }
            XCTFail("expected a stop")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        let held = CaptureTurn(path: path)
        defer { held.end() }
        CaptureTurn(path: path, patience: 30, unless: { true }).end()
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    /// A picture taken by another guiport process ended a running stream.
    func testAStreamReconnectsOnlyWhenTheConnectionWasDropped() throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("needs macOS 15") }
        func stream(_ code: SCStreamError.Code) -> Error { NSError(domain: SCStreamErrorDomain, code: code.rawValue) }
        XCTAssertTrue(LiveCapture.isDroppedConnection(stream(.failedApplicationConnectionInterrupted), hasRun: false))
        XCTAssertTrue(LiveCapture.isDroppedConnection(CaptureTurn.noAnswer(after: 10), hasRun: false))
        XCTAssertTrue(LiveCapture.isDroppedConnection(stream(.userDeclined), hasRun: true))
        XCTAssertFalse(LiveCapture.isDroppedConnection(stream(.userDeclined), hasRun: false), "no permission")
        XCTAssertFalse(LiveCapture.isDroppedConnection(stream(.userStopped), hasRun: true), "a person stopped it")
        XCTAssertFalse(LiveCapture.isDroppedConnection(stream(.systemStoppedStream), hasRun: true))
        XCTAssertFalse(LiveCapture.isDroppedConnection(GuiportError(code: "no_window", message: ""), hasRun: true))
        XCTAssertFalse(LiveCapture.isDroppedConnection(NSError(domain: "other", code: -3805), hasRun: true))
    }

    /// A late frame used to be able to replace the news that the stream ended.
    func testNothingFollowsTheEndOfAStream() async throws {
        guard #available(macOS 14.0, *) else { throw XCTSkip("needs macOS 14") }
        func stream() -> SCStream { SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil) }
        let receiver = FrameReceiver(), old = stream(), new = stream()
        let lost = NSError(domain: SCStreamErrorDomain, code: -3805)
        receiver.follow(old)
        receiver.stream(new, didStopWithError: lost)
        XCTAssertTrue(receiver.isFollowing(old), "news of another stream does not count")
        receiver.stream(old, didStopWithError: lost)
        XCTAssertFalse(receiver.isFollowing(old), "later frames are ignored")
        receiver.finish()
        var ended: [SCStream] = []
        for await case .ended(_, let stream) in receiver.events { ended.append(stream) }
        XCTAssertEqual(ended.count, 1)
        XCTAssertTrue(ended.first === old)
    }

    /// Otherwise an unattended Mac gets a System Settings window and the agent
    /// a wrong error.
    func testNoAnswerIsNotAMissingPermission() {
        XCTAssertTrue(ScreenCapture.isGranted { throw CaptureTurn.noAnswer(after: 10) })
        XCTAssertFalse(ScreenCapture.isGranted { throw GuiportError(code: "capture_failed", message: "denied") })
    }

    // MARK: - Streams next to screenshots

    /// From the same path, a stream and a screenshot cancelled each other's
    /// connection thousands of times a second.
    func testStreamsAndScreenshotsRunFromDifferentPrograms() throws {
        let folder = (path as NSString).deletingLastPathComponent
        let app = folder + "/guiport.app/", main = app + AppPrograms.main, stream = app + AppPrograms.stream
        for file in [main, stream] {
            try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            XCTAssertTrue(FileManager.default.createFile(atPath: file, contents: nil, attributes: [.posixPermissions: 0o755]))
        }
        let link = folder + "/guiport"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: main)
        let real = try XCTUnwrap(realpath(folder, nil).map { String(cString: $0) })
        XCTAssertEqual(AppPrograms.forStreams(from: link), real + "/guiport.app/" + AppPrograms.stream, "through Homebrew's link")
        XCTAssertNil(AppPrograms.forStreams(from: stream), "already there")
        XCTAssertEqual(CaptureHelper.program(at: stream), main)
        XCTAssertEqual(CaptureHelper.program(at: main), main)
        try FileManager.default.removeItem(atPath: stream)
        XCTAssertNil(AppPrograms.forStreams(from: main), "a build without the second copy")
    }

    func testOnlyOneStreamHoldsTheLiveConnection() {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var first = StreamSlot(path: path)
        XCTAssertNotNil(first)
        XCTAssertNil(StreamSlot(path: path))
        first = nil
        XCTAssertNotNil(StreamSlot(path: path))
        XCTAssertNotNil(StreamSlot(path: "/dev/null/stream.lock"), "no lock file: stream as usual")
    }

    // MARK: - Helper process

    func testAPictureSurvivesTheWayFromTheHelper() throws {
        let context = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        var reply = try CaptureHelper.reply(context.makeImage()!)
        let image = try CaptureHelper.image(from: &reply)
        XCTAssertEqual([image.width, image.height], [40, 30])
        XCTAssertEqual(image.colorSpace?.name, CGColorSpace.displayP3)
    }

    func testTheHelpersErrorArrivesUnchanged() {
        let sent = GuiportError(code: "no_window", message: "gone", hint: "look again")
        var reply = CaptureHelper.reply(sent)
        XCTAssertThrowsError(try CaptureHelper.image(from: &reply)) {
            let error = $0 as? GuiportError
            XCTAssertEqual([error?.code, error?.message, error?.hint], ["no_window", "gone", "look again"])
        }
        var nothing = Data()
        XCTAssertThrowsError(try CaptureHelper.image(from: &nothing)) {
            XCTAssertEqual(($0 as? GuiportError)?.code, "capture_refused")
        }
    }

    func testAStuckHelperIsStoppedAndGone() throws {
        XCTAssertEqual(try CaptureHelper.run("/bin/sh", ["-c", "printf hello"], limit: 5), Data("hello".utf8))
        let pidFile = path + ".pid"
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        XCTAssertThrowsError(try CaptureHelper.run("/bin/sh", ["-c", "echo $$ > '\(pidFile)'; exec sleep 30"], limit: 0.5)) {
            XCTAssertEqual(($0 as? GuiportError)?.code, "capture_timeout")
        }
        let pid = try XCTUnwrap(pid_t(String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), -1, "it would keep the connection")
    }

    /// `brew upgrade` removes the version that a running `serve` was started from.
    func testARemovedProgramIsNotStarted() {
        XCTAssertNil(CaptureHelper.program(at: "/nonexistent/Cellar/guiport/0.0.0/guiport"))
        XCTAssertEqual(CaptureHelper.installed(insteadOf: "/opt/homebrew/Cellar/guiport/0.1.79/guiport.app/Contents/MacOS/guiport"),
                       "/opt/homebrew/opt/guiport/guiport.app/Contents/MacOS/guiport")
        XCTAssertNil(CaptureHelper.installed(insteadOf: "/Applications/guiport.app/Contents/MacOS/guiport"))
        XCTAssertNil(CaptureHelper.program(at: "/bin/sh"))
        XCTAssertThrowsError(try CaptureHelper.run("/nonexistent/guiport", [], limit: 1)) {
            XCTAssertEqual(($0 as? GuiportError)?.message, "could not start the capture helper: No such file or directory")
        }
    }

    func testOnlyALostConnectionIsTriedAgain() throws {
        var calls = 0
        XCTAssertEqual(try CaptureHelper.retrying { () -> Int in
            calls += 1
            if calls < 3 { throw GuiportError(code: calls == 1 ? "capture_timeout" : "capture_refused", message: "") }
            return calls
        }, 3)
        calls = 0
        XCTAssertThrowsError(try CaptureHelper.retrying { () -> Int in calls += 1; throw GuiportError(code: "no_window", message: "") })
        XCTAssertEqual(calls, 1)
    }
}
#endif
