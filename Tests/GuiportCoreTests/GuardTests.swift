import XCTest
@testable import GuiportCore

final class GuardTests: XCTestCase {
    private func start(_ m: inout GuardMachine, at: TimeInterval = 0) {
        XCTAssertEqual(m.handle(.start(try! GuardConfig(maxMinutes: 60)), now: at), [])
        XCTAssertEqual(m.state, .guarded)
    }

    private let released: [GuardEffect] = [.stopWatchdogClean, .stopTap, .hideShield, .releasePowerAssertion]

    func testEveryLockCauseKeepsProtectionUntilTheLockIsVerified() {
        let causes: [(GuardEvent, String)] = [
            (.foreignInput, "foreign_input"), (.tapDisabled(reEnabled: false), "tap_disabled"),
            (.displayUncovered, "display_uncovered"), (.daemonSignal, "daemon_signal"),
            (.watchdogDied, "watchdog_died"), (.stop(keepUnlocked: false), "stop_requested"),
        ]
        for (event, reason) in causes {
            var m = GuardMachine(); start(&m)
            // Only the lock request: no .stopTap or .hideShield yet.
            XCTAssertEqual(m.handle(event, now: 1), [.lockNow(reason: reason)])
            XCTAssertEqual(m.state, .locking)
            XCTAssertEqual(m.handle(.foreignInput, now: 1), [], "one lock request is enough")
            XCTAssertEqual(m.handle(.sessionLocked, now: 2), released)
            XCTAssertEqual(m.state, .idle)
        }
    }

    func testAGuardCanStartAgainAfterALock() {
        var m = GuardMachine(); start(&m)
        _ = m.handle(.foreignInput, now: 1)
        _ = m.handle(.sessionLocked, now: 2)
        start(&m, at: 10)
        XCTAssertEqual(m.deadline, 3610)
    }

    func testAnAutomaticSessionLocksWhenNoCommandComes() {
        var m = GuardMachine()
        _ = m.handle(.start(try! GuardConfig(maxMinutes: 480, idle: 300)), now: 0)
        XCTAssertEqual(m.handle(.tick(now: 299), now: 299), [])
        _ = m.handle(.activity, now: 299)
        XCTAssertEqual(m.handle(.tick(now: 598), now: 598), [])
        XCTAssertEqual(m.handle(.tick(now: 599), now: 599), [.lockNow(reason: "idle")])
        _ = m.handle(.sessionLocked, now: 600)
        XCTAssertNil(m.idle)
        start(&m, at: 700)
        XCTAssertEqual(m.handle(.tick(now: 2000), now: 2000), [], "an explicit guard has no idle limit")
    }

    func testAnExplicitStartTakesOverAnAutomaticSession() {
        var m = GuardMachine()
        _ = m.handle(.start(try! GuardConfig(maxMinutes: 480, idle: 300)), now: 0)
        XCTAssertEqual(m.handle(.start(try! GuardConfig(maxMinutes: 60)), now: 10), [])
        XCTAssertEqual(m.deadline, 3610)
        XCTAssertEqual(m.handle(.tick(now: 1000), now: 1000), [])
        guard case .reject = m.handle(.start(try! GuardConfig(maxMinutes: 60)), now: 20).first else { return XCTFail("one explicit guard at a time") }
    }

    func testAgentsWaitAfterAPersonTouchedTheMac() {
        func blocks(_ touch: TimeInterval?, _ hardware: TimeInterval, _ own: TimeInterval?) -> Bool {
            PersonPresence.blocksUnlock(sinceTouch: touch, sinceHardwareInput: hardware, sinceOwnInput: own)
        }
        XCTAssertTrue(blocks(5, 90_000, nil), "a touch that locked the guard")
        XCTAssertTrue(blocks(nil, 5, nil), "typing at the lock screen")
        XCTAssertTrue(blocks(nil, 5, 60), "a person typed after guiport did")
        XCTAssertFalse(blocks(nil, 5, 5), "guiport's own typing")
        XCTAssertFalse(blocks(nil, 60, 61), "guiport's own, recorded a second earlier")
        XCTAssertFalse(blocks(120, 120, nil))
        XCTAssertFalse(blocks(nil, 90_000, nil))
    }

    func testMaxTimeExpires() {
        var m = GuardMachine(); start(&m)
        XCTAssertEqual(m.handle(.tick(now: 3599), now: 3599), [])
        XCTAssertEqual(m.handle(.tick(now: 3600), now: 3600), [.lockNow(reason: "max_time")])
    }

    func testStopKeepUnlockedReleasesAlsoWhenMacOSRefusesToLock() {
        var m = GuardMachine(); start(&m)
        XCTAssertEqual(m.handle(.stop(keepUnlocked: true), now: 1), released)
        XCTAssertEqual(m.state, .idle)
        start(&m)
        _ = m.handle(.foreignInput, now: 1)
        XCTAssertEqual(m.handle(.stop(keepUnlocked: true), now: 2), released)
    }

    func testARecoveredTapDoesNotLock() {
        var m = GuardMachine(); start(&m)
        XCTAssertEqual(m.handle(.tapDisabled(reEnabled: true), now: 1), [])
        XCTAssertEqual(m.state, .guarded)
    }

    func testRejectsDoubleStartAndStopWhenIdle() {
        var m = GuardMachine()
        XCTAssertTrue(m.handle(.stop(keepUnlocked: false), now: 0).first?.isReject == true)
        start(&m)
        XCTAssertTrue(m.handle(.start(try! GuardConfig()), now: 1).first?.isReject == true)
        XCTAssertEqual(m.state, .guarded)
    }

    func testAnExactNameBeatsALooserMatchWithMoreWindows() throws {
        let sticky = AppCandidate(name: "Sticky Notes", bundleId: "com.x.sticky", pid: 1, windowCount: 5, windowTitles: ["Groceries"])
        let notes = AppCandidate(name: "Notes", bundleId: "com.apple.Notes", pid: 2, windowCount: 0)
        XCTAssertEqual(try AppResolution.resolve(candidates: [sticky, notes], name: "notes", windowTitle: nil).pid, 2)
        XCTAssertEqual(try AppResolution.resolve(candidates: [sticky, notes], name: "Notes", windowTitle: "Groceries").pid, 2)
    }

    func testConfigCap() {
        XCTAssertThrowsError(try GuardConfig(maxMinutes: 481))
        XCTAssertThrowsError(try GuardConfig(maxMinutes: 0))
        XCTAssertNoThrow(try GuardConfig(maxMinutes: 480))
    }

    func testClassification() {
        XCTAssertEqual(classifyGuardEvent(.init(tagged: true, sourcePID: 42), ownPID: 42), .passThrough)
        XCTAssertEqual(classifyGuardEvent(.init(tagged: true, sourcePID: 99), ownPID: 42), .swallow)
        XCTAssertEqual(classifyGuardEvent(.init(tagged: false, sourcePID: 42), ownPID: 42), .swallowAndLock(reason: "untagged_input"))
        XCTAssertEqual(classifyGuardEvent(.init(tagged: true, sourcePID: nil), ownPID: 42), .passThrough)
    }

    /// A keep-awake helper that nudged the pointer every 5 seconds locked the Mac.
    func testOnlyABarePointerMoveFromAnotherProgramIsRefusedWithoutLocking() {
        XCTAssertEqual(classifyGuardEvent(.init(tagged: false, sourcePID: 99, isPointerMove: true), ownPID: 42), .swallow)
        XCTAssertEqual(classifyGuardEvent(.init(tagged: false, sourcePID: nil, isPointerMove: true), ownPID: 42), .swallowAndLock(reason: "untagged_input"))
        XCTAssertEqual(classifyGuardEvent(.init(tagged: false, sourcePID: 99, isPointerMove: false), ownPID: 42), .swallowAndLock(reason: "untagged_input"))
    }

    func testKeysThatMacOSCountedButGuiportDidNotPostAreFound() {
        var keys = UnseenKeyDetector(system: .max, posted: 7, now: 0)
        XCTAssertFalse(keys.check(system: .max, posted: 7, now: 0.1))
        XCTAssertFalse(keys.check(system: .max, posted: 9, now: 0.2), "posted, not counted by macOS yet")
        XCTAssertFalse(keys.check(system: 1, posted: 9, now: 0.3), "both counted, across a wraparound")
        XCTAssertTrue(keys.check(system: 2, posted: 9, now: 0.4), "one more than posted")
    }

    /// macOS counted the last key of an unlock 0.2 s late, and the guard took
    /// it for a person: it locked and kept agents out for two minutes.
    func testLateKeysOfTheUnlockAreNotAPerson() {
        var keys = UnseenKeyDetector(system: 10, posted: 0, now: 0, lateUntil: 2)
        XCTAssertFalse(keys.check(system: 11, posted: 0, now: 0.2), "the unlock's own Return")
        XCTAssertFalse(keys.check(system: 11, posted: 1, now: 0.3), "guiport posted a key")
        XCTAssertFalse(keys.check(system: 12, posted: 1, now: 0.4), "and macOS counted it")
        XCTAssertTrue(keys.check(system: 13, posted: 1, now: 2), "a person, after the late keys")
        var hardware = UnseenKeyDetector(system: 10, posted: 0, now: 0)
        XCTAssertTrue(hardware.check(system: 11, posted: 0, now: 0.1), "a real keyboard counts at once")
    }

    func testALostPressDoesNotHideAPersonForLong() {
        var keys = UnseenKeyDetector(system: 0, posted: 0, now: 0)
        XCTAssertFalse(keys.check(system: 0, posted: 3, now: 0.1))
        XCTAssertFalse(keys.check(system: 0, posted: 3, now: 1.2))
        XCTAssertTrue(keys.check(system: 1, posted: 3, now: 1.3))
    }

    func testALockMadeByOtherMeansEndsTheGuard() {
        var m = GuardMachine(); start(&m)
        XCTAssertEqual(m.handle(.sessionLocked, now: 1), released)
        XCTAssertEqual(m.state, .idle)
        XCTAssertEqual(m.handle(.sessionLocked, now: 2), [])
    }

    func testWatchdogLocksOnDeathAndSilenceButNotOnACleanStop() {
        var link = WatchdogProtocol()
        XCTAssertEqual(link.received(Data(".".utf8)), .keepWatching)
        XCTAssertEqual(link.received(nil), .lockNow, "no heartbeat: the daemon hangs")
        XCTAssertEqual(link.received(Data()), .lockNow, "closed pipe: the daemon died")
        var clean = WatchdogProtocol()
        XCTAssertEqual(clean.received(Data("..ST".utf8)), .keepWatching)
        XCTAssertEqual(clean.received(Data("OP\n".utf8)), .exitClean, "STOP may arrive in pieces")
    }

    func testScreenLockedMapping() {
        XCTAssertTrue(GuardMachine.blocksScreenWork(.locked))
        XCTAssertFalse(GuardMachine.blocksScreenWork(.guarded))
        XCTAssertFalse(GuardMachine.blocksScreenWork(.unlocked))
        XCTAssertEqual(GuiportError.screenLocked().code, "screen_locked")
    }

    func testPIDResolutionAndWindowPreference() throws {
        let a = AppCandidate(name: "Chrome", bundleId: "com.google.Chrome", pid: 100, windowCount: 0)
        let b = AppCandidate(name: "Chrome", bundleId: "com.google.Chrome", pid: 200, windowCount: 2, windowTitles: ["Profile B"])
        let c = AppCandidate(name: "Chrome", bundleId: "com.google.Chrome", pid: 300, windowCount: 1, windowTitles: ["Profile A"])
        XCTAssertEqual(try AppResolution.resolve(candidates: [a, b, c], name: "pid:100", windowTitle: nil).pid, 100)
        XCTAssertEqual(try AppResolution.resolve(candidates: [a, b, c], name: "com.google.Chrome", windowTitle: nil).pid, 200)
        XCTAssertEqual(try AppResolution.resolve(candidates: [a, b, c], name: "Chrome", windowTitle: "Profile A").pid, 300)
        XCTAssertThrowsError(try AppResolution.resolve(candidates: [a], name: "pid:999", windowTitle: nil))
        XCTAssertThrowsError(try AppResolution.resolve(candidates: [a], name: "pid:abc", windowTitle: nil))
    }
}

extension GuardEffect {
    fileprivate var isReject: Bool { if case .reject = self { return true }; return false }
}
