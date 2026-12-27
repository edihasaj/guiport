import XCTest
@testable import GuiportCore

final class UnlockWireTests: XCTestCase {
    func testRequests() {
        for request in [UnlockWire.Request.status, .unlock, .guarded] {
            XCTAssertEqual(UnlockWire.request(from: UnlockWire.encode(request).dropLast()), request)
        }
        for bad in ["", "{}", "[]", "{\"op\":1}", "{\"op\":\"password\"}", "{\"op\":"] {
            XCTAssertNil(UnlockWire.request(from: Data(bad.utf8)), bad)
        }
        XCTAssertNil(UnlockWire.request(from: Data(repeating: 0x20, count: UnlockWire.maxLine + 1)))
    }

    func testRepliesAreOneLine() {
        for failure in UnlockWire.Failure.allCases {
            let data = UnlockWire.encode(.failure(failure))
            XCTAssertEqual(data.filter { $0 == 0x0A }.count, 1)
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            XCTAssertEqual(object?["code"] as? String, failure.rawValue)
        }
    }

    func testViewersAreCountedByLocalPort() {
        let netstat = """
        Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)
        tcp4       0      0  192.0.2.1.5900         192.0.2.2.64400        ESTABLISHED
        tcp4       0      0  192.0.2.1.50098        192.0.2.3.5900         ESTABLISHED
        tcp4       0      0  *.5900                 *.*                    LISTEN
        tcp6       0      0  fe80::1.5900           fe80::2.50000          ESTABLISHED
        tcp4       0      0  192.0.2.1.5900         192.0.2.2.64401        TIME_WAIT
        tcp4       0      0  192.0.2.1.15900        192.0.2.2.64402        ESTABLISHED
        """
        XCTAssertEqual(UnlockWire.viewerCount(netstat: netstat), 2)
        XCTAssertEqual(UnlockWire.viewerCount(netstat: ""), 0)
    }

    /// Key names as macOS 27.3 reports them.
    func testConsoleUser() {
        var user: [String: Any] = ["kCGSSessionOnConsoleKey": true, "kCGSSessionUserIDKey": 501, "CGSSessionScreenIsLocked": true]
        XCTAssertEqual(UnlockWire.consoleUser(in: [user])?.uid, 501)
        XCTAssertEqual(UnlockWire.consoleUser(in: [user])?.locked, true)
        user["CGSSessionScreenIsLocked"] = nil
        XCTAssertEqual(UnlockWire.consoleUser(in: [user])?.locked, false)
        user["kCGSSessionOnConsoleKey"] = false
        XCTAssertNil(UnlockWire.consoleUser(in: [user]))
        XCTAssertNil(UnlockWire.consoleUser(in: []))
    }
}
