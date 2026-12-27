#if os(macOS)
import Foundation
import GuiportCore
import GuiportMacAdapter
import XCTest

/// Plays a Mac: typing the right password unlocks it, closing the last
/// connection locks it.
private final class FakeMac: @unchecked Sendable, UnlockConnecting {
    private let lock = NSLock()
    private var _locked = true, _typed = "", _connects = 0, _closed = 0, _alive = true
    var viewers: Int? = 0
    var viewersAfterWake: Int? = 1
    var uid = getuid()
    var connectError: UnlockError?
    var unlocks = true
    var unlockAfterCharacters: Int?

    private func sync<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    var locked: Bool { get { sync { _locked } } set { sync { _locked = newValue } } }
    var typed: String { sync { _typed } }
    var connects: Int { sync { _connects } }
    var closed: Int { sync { _closed } }
    func drop() { sync { _alive = false } }

    var checks: UnlockChecks { UnlockChecks(console: { [self] in (uid, locked) }, viewers: { [self] in viewers }) }

    func connect(user: String, password: String) throws -> UnlockConnection {
        if let connectError { throw connectError }
        sync { _connects += 1; _alive = true }
        return Connection(mac: self)
    }

    private final class Connection: UnlockConnection {
        let mac: FakeMac
        init(mac: FakeMac) { self.mac = mac }
        var isAlive: Bool { mac.sync { mac._alive } }
        func wake() throws { mac.viewers = mac.viewersAfterWake }
        func typePasswordAndReturn(_ password: String, isLocked: () -> Bool, isWanted: () -> Bool) throws {
            for (index, character) in password.enumerated() {
                if index == mac.unlockAfterCharacters { mac.locked = false }
                guard isLocked() else { throw UnlockError.notLocked }
                guard isWanted() else { throw UnlockError.cancelled }
                mac.sync { mac._typed.append(character) }
            }
            if mac.unlocks { mac.locked = false }
        }
        func close() { mac.viewers = 0; mac.sync { mac._closed += 1; mac._locked = true } }
    }
}

final class UnlockHelperServerTests: XCTestCase {
    private var directory: URL!
    private var root: UnlockRoot!
    private var mac: FakeMac!
    private var server: UnlockHelperServer!
    private var sessions: [XCTestExpectation] = []

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: "/private/tmp/guiport-unlock-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        root = UnlockRoot(root: directory)
        try UnlockStorage.writeCredential("Fake-Pw_9!", root: root)
        try UnlockStorage.writeConfig(UnlockConfig(uid: getuid(), user: "tester", enabled: true, version: "test"), root: root)
        mac = FakeMac()
        var timing = UnlockHelperServer.Timing()
        timing.unlock = 0.4; timing.guarded = 0.4; timing.idleClient = 0.4
        server = UnlockHelperServer(root: root, checks: mac.checks, connector: mac, timing: timing)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func connect() -> UnlockSocket {
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        let done = expectation(description: "session ended"), helperEnd = UnlockSocket(fd: pair[0]), server = self.server!
        sessions.append(done)
        Thread.detachNewThread { server.serve(helperEnd); done.fulfill() }
        return UnlockSocket(fd: pair[1])
    }

    private func ask(_ client: UnlockSocket, _ request: UnlockWire.Request) -> [String: Any] {
        client.send(UnlockWire.encode(request))
        return next(client)
    }
    private func next(_ client: UnlockSocket) -> [String: Any] {
        guard case .line(let line) = client.readLine(timeout: 3) else { return [:] }
        XCTAssertFalse(String(decoding: line, as: UTF8.self).contains("Fake-Pw"))
        return (try? JSONSerialization.jsonObject(with: line) as? [String: Any]) ?? [:]
    }
    private func waitForSessions() { wait(for: sessions, timeout: 8); sessions = [] }

    func testUnlocksHoldsAndLocksWhenTheClientLeavesTwice() {
        for round in 1...2 {
            var client: UnlockSocket? = connect()
            XCTAssertEqual(ask(client!, .unlock)["event"] as? String, "typed")
            XCTAssertEqual(ask(client!, .guarded)["event"] as? String, "holding")
            XCTAssertFalse(mac.locked)
            XCTAssertEqual(mac.typed, String(repeating: "Fake-Pw_9!", count: round))
            client = nil
            waitForSessions()
            XCTAssertTrue(mac.locked)
            XCTAssertEqual(mac.closed, round)
        }
    }

    func testSecondAgentIsToldBusyAndStatusStillAnswers() {
        let first = connect()
        _ = ask(first, .unlock); _ = ask(first, .guarded)
        XCTAssertEqual(ask(connect(), .status)["active"] as? Bool, true)
        XCTAssertEqual(ask(connect(), .unlock)["code"] as? String, "unlock_busy")
        XCTAssertFalse(mac.locked, "a refused client must not end the first session")
        mac.drop()
        waitForSessions()
        XCTAssertTrue(mac.locked)
    }

    func testLocksWhenNoCoverArrives() {
        let client = connect()
        XCTAssertEqual(ask(client, .unlock)["event"] as? String, "typed")
        XCTAssertEqual(next(client)["code"] as? String, "unlock_failed")
        waitForSessions()
        XCTAssertTrue(mac.locked)
    }

    func testGivesUpWhenTheMacStaysLocked() {
        mac.unlocks = false
        let client = connect()
        _ = ask(client, .unlock)
        XCTAssertEqual(next(client)["code"] as? String, "unlock_failed")
        waitForSessions()
        XCTAssertEqual(mac.closed, 1)
        // A second one in a row turns unlocking off, before macOS blocks sign-in.
        let second = connect()
        _ = ask(second, .unlock); _ = next(second)
        waitForSessions()
        XCTAssertEqual(ask(connect(), .unlock)["code"] as? String, "unlock_disabled")
        waitForSessions()
        XCTAssertEqual(mac.connects, 2)
    }

    /// Leaving early must not hide a failed attempt from the count.
    func testCountsFailuresOfClientsThatLeftAndRemembersThem() throws {
        mac.unlocks = false
        var client: UnlockSocket? = connect()
        XCTAssertEqual(ask(client!, .unlock)["event"] as? String, "typed")
        client = nil
        waitForSessions()
        XCTAssertEqual(try UnlockStorage.readConfig(root: root).failedUnlocks, 1)
        mac.unlocks = true
        client = connect()
        _ = ask(client!, .unlock); _ = ask(client!, .guarded)
        client = nil
        waitForSessions()
        XCTAssertNil(try UnlockStorage.readConfig(root: root).failedUnlocks, "a success starts over")
        XCTAssertTrue(mac.locked)
    }

    func testStopsTypingOnceTheMacIsUnlocked() {
        mac.unlockAfterCharacters = 3
        XCTAssertEqual(ask(connect(), .unlock)["code"] as? String, "unlock_not_locked")
        waitForSessions()
        XCTAssertEqual(mac.typed, "Fak")
    }

    func testRefusesWithoutConnecting() {
        func code(_ change: () -> Void) -> String? { change(); return ask(connect(), .unlock)["code"] as? String }
        XCTAssertEqual(code { mac.viewers = 1 }, "unlock_viewer_connected")
        XCTAssertEqual(code { mac.viewers = nil }, "unlock_viewer_connected")
        XCTAssertEqual(code { mac.viewers = 0; mac.locked = false }, "unlock_not_locked")
        XCTAssertEqual(code { mac.locked = true; mac.uid += 1 }, "unlock_not_console_user")
        XCTAssertEqual(code { mac.uid -= 1; try? UnlockStorage.setEnabled(false, root: root) }, "unlock_disabled")
        waitForSessions()
        XCTAssertEqual(mac.connects, 0)
    }

    func testDoesNotTypeWhenSomebodyConnectedMeanwhile() {
        mac.viewersAfterWake = 2
        XCTAssertEqual(ask(connect(), .unlock)["code"] as? String, "unlock_viewer_connected")
        waitForSessions()
        XCTAssertEqual(mac.typed, "")
        XCTAssertEqual(mac.closed, 1)
    }

    func testRefusedPasswordIsForgottenAndNeverRetried() {
        mac.connectError = .passwordRefused
        XCTAssertEqual(ask(connect(), .unlock)["code"] as? String, "unlock_password_refused")
        XCTAssertFalse(UnlockStorage.hasCredential(root: root))
        mac.connectError = nil
        XCTAssertEqual(ask(connect(), .unlock)["code"] as? String, "unlock_not_set_up")
        waitForSessions()
        XCTAssertEqual(mac.connects, 0)
    }

    func testBadAndSilentClientsAreDropped() {
        let bad = connect()
        bad.send(Data("nonsense\n".utf8))
        XCTAssertEqual(next(bad)["ok"] as? Bool, false)
        let endless = connect()
        endless.send(Data(repeating: 0x41, count: UnlockWire.maxLine * 2))
        let silent = connect()
        XCTAssertEqual(silent.readLine(timeout: 3), .closed)
        waitForSessions()
    }
}
#endif
