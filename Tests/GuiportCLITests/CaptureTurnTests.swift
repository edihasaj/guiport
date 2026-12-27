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
}
#endif
