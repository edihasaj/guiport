#if os(macOS)
import Foundation
import GuiportCore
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

    /// Otherwise an unattended Mac gets a System Settings window and the agent
    /// a wrong error.
    func testNoAnswerIsNotAMissingPermission() {
        XCTAssertTrue(ScreenCapture.isGranted { throw CaptureTurn.noAnswer(after: 10) })
        XCTAssertFalse(ScreenCapture.isGranted { throw GuiportError(code: "capture_failed", message: "denied") })
    }

    // MARK: - Helper process

    func testAPictureSurvivesTheWayFromTheHelper() throws {
        let context = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        let image = try CaptureHelper.image(from: CaptureHelper.reply(context.makeImage()!))
        XCTAssertEqual([image.width, image.height], [40, 30])
        XCTAssertEqual(image.colorSpace?.name, CGColorSpace.displayP3)
    }

    func testTheHelpersErrorArrivesUnchanged() {
        let sent = GuiportError(code: "no_window", message: "gone", hint: "look again")
        XCTAssertThrowsError(try CaptureHelper.image(from: CaptureHelper.reply(sent))) {
            let error = $0 as? GuiportError
            XCTAssertEqual([error?.code, error?.message, error?.hint], ["no_window", "gone", "look again"])
        }
        XCTAssertThrowsError(try CaptureHelper.image(from: Data())) {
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
