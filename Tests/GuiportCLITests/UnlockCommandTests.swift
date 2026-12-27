#if os(macOS)
import Foundation
import GuiportMacAdapter
import XCTest

final class UnlockCommandTests: XCTestCase {
    private var root: UnlockRoot!

    override func setUpWithError() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/guiport-unlock-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        root = UnlockRoot(root: directory)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root.root) }

    private func mode(_ url: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }
    private func setUpFiles() throws {
        try UnlockStorage.writeCredential("s3cret", root: root)
        try UnlockStorage.writeConfig(UnlockConfig(uid: 501, user: "tester", enabled: true, version: "test"), root: root)
        try UnlockStorage.installPlist(UnlockHelperPlist.dictionary(root: root), root: root)
    }

    func testStatusAnswersWithoutSetupOrRoot() throws {
        let out = try CLI.run(["unlock", "status"], timeout: 10)
        XCTAssertEqual(out.code, 0, out.stderr)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(out.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(object["ok"] as? Bool, true)
        XCTAssertNotNil(object["set_up"])
    }

    func testChangesNeedRoot() throws {
        try XCTSkipIf(geteuid() == 0)
        for command in ["setup", "on", "off", "remove"] {
            let out = try CLI.run(["unlock", command], timeout: 10)
            XCTAssertNotEqual(out.code, 0)
            XCTAssertTrue((out.stdout + out.stderr).contains("unlock_needs_root"), command)
        }
    }

    /// The checks fail closed, so a format they do not understand would look
    /// like "refused" forever. A test Mac may have nobody at its screen.
    func testRealMacIsUnderstood() throws {
        XCTAssertNotNil(UnlockChecks.real.viewers())
        let console = try XCTUnwrapOrSkip(UnlockChecks.real.console(), "nobody at the screen")
        XCTAssertEqual(console.locked, GuardSession.isLocked())
    }
    private func XCTUnwrapOrSkip<T>(_ value: T?, _ reason: String) throws -> T {
        guard let value else { throw XCTSkip(reason) }
        return value
    }

    func testLaunchdRunsOnlyTheRootOwnedCopy() {
        XCTAssertEqual(UnlockHelperPlist.dictionary(root: UnlockRoot())["ProgramArguments"] as? [String],
                       ["/Library/PrivilegedHelperTools/com.guiport.unlock-helper", "unlock-helper"])
    }

    func testFilesArePrivateExcludedFromBackupAndRemoved() throws {
        try setUpFiles()
        XCTAssertEqual(try UnlockStorage.readCredential(root: root), "s3cret")
        XCTAssertEqual(try mode(root.credential), 0o600)
        XCTAssertEqual(try mode(root.config), 0o600)
        XCTAssertEqual(try mode(root.supportDir), 0o700)
        XCTAssertEqual(try root.credential.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.supportDir.path).sorted(), ["config.json", "credential"])
        try UnlockStorage.removeAll(root: root)
        for url in [root.supportDir, root.plist] { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
    }

    func testSymlinkedCredentialIsNotTrusted() throws {
        try setUpFiles()
        let elsewhere = root.root.appendingPathComponent("elsewhere")
        try Data("planted".utf8).write(to: elsewhere)
        try FileManager.default.removeItem(at: root.credential)
        try FileManager.default.createSymbolicLink(at: root.credential, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try UnlockStorage.readCredential(root: root))
        try UnlockStorage.removeAll(root: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere.path))
    }

    func testWorldWritableFolderIsRefused() throws {
        try setUpFiles()
        chmod(root.supportDir.path, 0o777)
        XCTAssertThrowsError(try UnlockStorage.readCredential(root: root))
        XCTAssertThrowsError(try UnlockStorage.writeCredential("x", root: root))
    }

    func testRemoveKeepsFilesItDidNotCreate() throws {
        try setUpFiles()
        let foreign = root.supportDir.appendingPathComponent("notes.txt")
        try Data("mine".utf8).write(to: foreign)
        XCTAssertThrowsError(try UnlockStorage.removeAll(root: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path))
        XCTAssertFalse(UnlockStorage.hasCredential(root: root))
    }
}
#endif
