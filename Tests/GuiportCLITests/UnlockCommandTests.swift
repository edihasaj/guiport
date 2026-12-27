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
                       ["/Library/PrivilegedHelperTools/com.guiport.unlock-helper.app/Contents/MacOS/guiport", "unlock-helper"])
    }

    /// macOS kills a program that was signed as part of an app and then copied
    /// out of it, so the copy must be the whole app.
    func testInstallsTheWholeAppAndRefusesAnotherProgram() throws {
        let contents = root.root.appendingPathComponent("source.app/Contents"), files = FileManager.default
        for folder in ["MacOS", "Resources", "_CodeSignature"] {
            try files.createDirectory(at: contents.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let program = contents.appendingPathComponent("MacOS/guiport")
        try files.copyItem(atPath: "/usr/bin/true", toPath: program.path)
        for name in ["Info.plist", "Resources/icon", "_CodeSignature/CodeResources"] {
            try Data(name.utf8).write(to: contents.appendingPathComponent(name))
        }
        let installed = root.helperApp.appendingPathComponent("Contents")
        XCTAssertThrowsError(try UnlockProgram.install(from: program, root: root), "it is not the running program")
        XCTAssertFalse(files.fileExists(atPath: root.helperApp.path))
        try UnlockProgram.install(from: program, root: root) { copy in
            XCTAssertEqual(try? self.mode(copy), 0o600, "nobody else reads an unchecked copy")
            return true
        }
        XCTAssertEqual(try files.subpathsOfDirectory(atPath: installed.path).sorted(), try files.subpathsOfDirectory(atPath: contents.path).sorted())
        XCTAssertEqual(try mode(root.helperBinary), 0o755)
        XCTAssertEqual(try mode(installed.appendingPathComponent("Info.plist")), 0o644)
        try files.createSymbolicLink(atPath: contents.appendingPathComponent("Resources/link").path, withDestinationPath: "/etc/hosts")
        XCTAssertThrowsError(try UnlockProgram.install(from: program, root: root) { _ in true })
        try UnlockProgram.remove(root: root)
        XCTAssertFalse(files.fileExists(atPath: root.helperApp.path))
    }

    func testRemembersItsOwnLastInputAcrossRestarts() throws {
        let path = root.root.appendingPathComponent("last-input").path
        XCTAssertNil(OwnInputRecord(path: path).age(), "unknown: hardware input then counts as a person's")
        var record = OwnInputRecord(path: path)
        record.note()
        XCTAssertLessThan(try XCTUnwrap(OwnInputRecord(path: path).age()), 5)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90)], ofItemAtPath: path)
        record.note()
        XCTAssertEqual(try XCTUnwrap(record.age()), 90, accuracy: 5, "at most one write a second")
    }

    func testRecognisesTheRunningProgram() throws {
        let own = try XCTUnwrap(Bundle.main.executableURL)
        XCTAssertTrue(UnlockProgram.isRunningProgram(own))
        XCTAssertFalse(UnlockProgram.isRunningProgram(URL(fileURLWithPath: "/usr/bin/true")))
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
