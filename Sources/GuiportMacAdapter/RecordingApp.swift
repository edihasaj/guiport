import Darwin
import Foundation
import Security

/// The copy of `guiport.app` that records the screen.
///
/// macOS asks "guiport is requesting to bypass the system private window picker"
/// once for every place an app records from. Homebrew gives each version a folder
/// of its own, so every update raised that question again on every Mac. This copy
/// always lies in the same place, and an update replaces it there.
enum RecordingApp {
    static let requirement = """
        anchor apple generic and identifier "com.edihasaj.guiport" and certificate leaf[subject.OU] = "T8J48M4QVY" \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate 1[field.1.2.840.113635.100.6.2.6] exists
        """
    static var folder: String { SessionBridge.guiportDir + "/app" }

    /// The program to record with instead of `own`, brought up to date first.
    /// `nil` for a build that is not the signed app, or when there is no copy:
    /// recording from `own` still works, macOS then may ask.
    static func program(for own: String, folder: String = folder, patience: TimeInterval = 5,
                        isGenuine: (_ app: String, _ thorough: Bool) -> Bool = { isGenuine($0, thorough: $1) }) -> String? {
        let app = folder + "/guiport.app", program = app + "/" + AppPrograms.main
        guard let own = real(own), own.hasSuffix("/guiport.app/" + AppPrograms.main) else { return nil }
        if own == real(program) { return program }
        // The copy follows what is installed, also back to an older version. A
        // `serve` from before an update must not put its own version back.
        let installed = CaptureHelper.installed(insteadOf: own).flatMap(real) ?? own
        let source = String(installed.dropLast(AppPrograms.main.count + 1))
        guard isCopy(app, of: source) || replace(app, with: source, in: folder, patience: patience, isGenuine: isGenuine)
        else { return nil }
        return access(program, X_OK) == 0 ? program : nil
    }

    private static func real(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    /// The same version, and programs of the same size and date, which copying keeps.
    private static func isCopy(_ app: String, of source: String) -> Bool {
        guard let copy = stamp(of: app), let new = stamp(of: source) else { return false }
        return copy == new && FileManager.default.contentsEqual(atPath: app + "/Contents/Info.plist",
                                                                andPath: source + "/Contents/Info.plist")
    }

    private static func stamp(of app: String) -> [Int]? {
        let stamps = [AppPrograms.main, AppPrograms.stream].map { path -> [Int]? in
            var info = stat()
            guard stat(app + "/" + path, &info) == 0 else { return nil }
            return [Int(info.st_size), info.st_mtimespec.tv_sec]
        }
        return stamps.contains(nil) ? nil : stamps.compactMap { $0 }.flatMap { $0 }
    }

    /// Never leaves a half copy in place, and only puts a genuine guiport there.
    private static func replace(_ app: String, with source: String, in folder: String, patience: TimeInterval,
                                isGenuine: (String, Bool) -> Bool) -> Bool {
        // Quick, for builds signed by somebody else: they come here every time.
        guard isGenuine(source, false) else { return false }
        let files = FileManager.default
        try? files.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(folder + "/lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { return false }
        defer { close(lock) }
        let end = Date().addingTimeInterval(patience)
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < end else { return false }
            usleep(20_000)
        }
        // Another process may just have done it.
        if isCopy(app, of: source) { return true }

        // Nobody else writes here while the lock is held, so this is left over.
        let new = folder + "/new.app"
        try? files.removeItem(atPath: new)
        defer { try? files.removeItem(atPath: new) }
        guard (try? files.copyItem(atPath: source, toPath: new)) != nil, isGenuine(new, true) else { return false }
        // Swapping keeps a program in place at every moment.
        return renamex_np(new, app, UInt32(RENAME_SWAP)) == 0 || rename(new, app) == 0
    }

    /// Signed by guiport's developer. `thorough`: and every file is intact.
    static func isGenuine(_ app: String, thorough: Bool) -> Bool {
        var code: SecStaticCode?, rule: SecRequirement?
        let flags = thorough ? kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode : kSecCSBasicValidateOnly
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: app) as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: flags), rule) == errSecSuccess
    }
}
