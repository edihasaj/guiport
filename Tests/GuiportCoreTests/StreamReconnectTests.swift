import XCTest

@testable import GuiportCore

final class StreamReconnectTests: XCTestCase {
    func testGivesUpAfterFiveLossesInARow() {
        var policy = StreamReconnect()
        let waits = (1...6).map { _ in policy.delay(afterRunning: 0.5) }
        XCTAssertEqual(waits.dropLast().compactMap { $0 }, [0.2, 0.4, 0.8, 1.6, 3.2])
        XCTAssertNil(waits[5])
    }

    func testAStreamThatRanWellStartsCountingAgain() {
        var policy = StreamReconnect()
        for _ in 1...20 { XCTAssertEqual(policy.delay(afterRunning: 5), 0.2) }
        XCTAssertEqual(policy.delay(afterRunning: 1), 0.4)
    }
}
