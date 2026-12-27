#if os(macOS)
import Darwin
import Foundation
import XCTest

@testable import GuiportMacAdapter

/// Every update made macOS ask again whether guiport may record the screen,
/// because each version lay in a folder of its own.
final class RecordingAppTests: XCTestCase {
    private var root = ""
    private var folder: String { root + "/fixed" }
    private var fixed: String { folder + "/guiport.app/" + AppPrograms.main }

    override func setUpWithError() throws {
        let path = FileManager.default.temporaryDirectory.path + "/recording-app-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        root = try XCTUnwrap(realpath(path, nil).map { String(cString: $0) })
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: root) }

    func testEveryVersionRecordsFromTheSamePlace() throws {
        XCTAssertEqual(program(for: try install("0.2.2", "first")), fixed)
        XCTAssertEqual(try text(fixed), "first")
        XCTAssertEqual(program(for: try install("0.2.10", "second")), fixed)
        XCTAssertEqual(try text(fixed), "second")
        XCTAssertEqual(AppPrograms.forStreams(from: fixed), folder + "/guiport.app/" + AppPrograms.stream)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), ["guiport.app", "lock"])
    }

    func testAnUnchangedAppIsNotCopiedAgain() throws {
        let own = try install("0.2.2", "same")
        XCTAssertEqual(program(for: own), fixed)
        var checks = 0
        XCTAssertEqual(RecordingApp.program(for: own, folder: folder) { _, _ in checks += 1; return true }, fixed)
        XCTAssertEqual(RecordingApp.program(for: fixed, folder: folder) { _, _ in checks += 1; return true }, fixed, "from there itself")
        XCTAssertEqual(checks, 0)
    }

    /// A `serve` from before the update may still run, and an update may turn
    /// out bad. Either way the installed version counts.
    func testTheCopyFollowsWhatHomebrewHasInstalled() throws {
        let old = try install("0.2.9", "old", in: "Cellar/guiport/0.2.9"), new = try install("0.3.0", "new", in: "Cellar/guiport/0.3.0")
        try link("0.3.0")
        XCTAssertEqual(program(for: old), fixed)
        XCTAssertEqual(try text(fixed), "new")
        try link("0.2.9")
        XCTAssertEqual(program(for: new), fixed)
        XCTAssertEqual(try text(fixed), "old", "back to the older version")
    }

    func testADamagedCopyIsReplaced() throws {
        let own = try install("0.2.2", "good")
        XCTAssertEqual(program(for: own), fixed)
        try FileManager.default.removeItem(atPath: fixed)
        XCTAssertEqual(program(for: own), fixed)
        XCTAssertEqual(try text(fixed), "good")
    }

    /// A process that hangs during the copy must not stop every capture.
    func testAStuckCopyIsNotWaitedForForever() throws {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let lock = open(folder + "/lock", O_CREAT | O_RDWR, 0o600)
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX), 0)
        XCTAssertNil(RecordingApp.program(for: try install("0.2.2", "x"), folder: folder, patience: 0.2) { _, _ in true })
    }

    func testANewBuildOfTheSameVersionReplacesTheCopy() throws {
        XCTAssertEqual(program(for: try install("0.2.2", "one")), fixed)
        XCTAssertEqual(program(for: try install("0.2.2", "another", in: "elsewhere")), fixed)
        XCTAssertEqual(try text(fixed), "another")
    }

    func testOnlyAGenuineAppIsPutThere() throws {
        XCTAssertEqual(program(for: try install("0.2.2", "good")), fixed)
        let bad = try install("0.2.3", "bad")
        XCTAssertNil(RecordingApp.program(for: bad, folder: folder), "not signed by guiport's developer")
        XCTAssertNil(RecordingApp.program(for: bad, folder: folder) { _, thorough in !thorough }, "damaged")
        XCTAssertEqual(try text(fixed), "good")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), ["guiport.app", "lock"])
        XCTAssertNil(program(for: root + "/build/debug/guiport"), "a bare build records from where it is")
    }

    func testManyProcessesAtOnceMakeOneCopy() throws {
        let own = try install("0.2.2", "same"), results = Results()
        DispatchQueue.concurrentPerform(iterations: 16) { _ in results.add(self.program(for: own)) }
        XCTAssertEqual(results.all, Array(repeating: fixed, count: 16))
        XCTAssertEqual(try text(fixed), "same")
    }

    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var all: [String?] = []
        func add(_ value: String?) { lock.withLock { all.append(value) } }
    }

    private func program(for own: String) -> String? { RecordingApp.program(for: own, folder: folder) { _, _ in true } }
    private func text(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

    private func link(_ version: String) throws {
        let opt = root + "/opt/guiport"
        try FileManager.default.createDirectory(atPath: root + "/opt", withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: opt)
        try FileManager.default.createSymbolicLink(atPath: opt, withDestinationPath: "../Cellar/guiport/" + version)
    }

    private func install(_ version: String, _ content: String, in place: String? = nil) throws -> String {
        let app = root + "/\(place ?? version)/guiport.app/"
        for file in [AppPrograms.main, AppPrograms.stream] {
            try FileManager.default.createDirectory(atPath: ((app + file) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try content.write(toFile: app + file, atomically: true, encoding: .utf8)
            chmod(app + file, 0o755)
        }
        XCTAssertTrue(NSDictionary(dictionary: ["CFBundleVersion": version]).write(toFile: app + "Contents/Info.plist", atomically: true))
        return app + AppPrograms.main
    }
}
#endif
