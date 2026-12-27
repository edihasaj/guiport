#if os(macOS)
import Foundation
import GuiportCore
import XCTest

@testable import GuiportMacAdapter

/// Two screenshots that started together right after an unlock hung forever:
/// macOS dropped both connections to its capture service and never called back.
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
}
#endif
