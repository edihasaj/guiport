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
    static func program(for own: String, folder: String = folder, isGenuine: (String) -> Bool = isGenuine) -> String? {
        guard ProcessInfo.processInfo.environment["GUIPORT_RECORD_IN_PLACE"] != "1" else { return nil }
        let app = folder + "/guiport.app", program = app + "/" + AppPrograms.main
        guard let real = realpath(own, nil) else { return nil }
        defer { free(real) }
        let own = String(cString: real)
        guard own.hasSuffix("/guiport.app/" + AppPrograms.main) else { return nil }
        if let there = realpath(program, nil) {
            defer { free(there) }
            if own == String(cString: there) { return program }
        }
        let source = String(own.dropLast(AppPrograms.main.count + 1))
        if !isCurrent(app, source) {
            guard replace(app, with: source, in: folder, isGenuine: isGenuine) else { return nil }
        }
        return access(program, X_OK) == 0 ? program : nil
    }

    /// Whether the copy is as new as `source`. An older guiport that still runs
    /// uses the newer copy instead of putting its own back.
    static func isCurrent(_ app: String, _ source: String) -> Bool {
        guard let copy = version(of: app), let new = version(of: source) else { return false }
        if copy != new { return new.lexicographicallyPrecedes(copy) }
        // The same version, built again.
        return stamp(of: app) == stamp(of: source)
    }

    private static func version(of app: String) -> [Int]? {
        let info = NSDictionary(contentsOfFile: app + "/Contents/Info.plist")
        guard let text = info?["CFBundleVersion"] as? String else { return nil }
        let parts = text.split(separator: ".").map { Int($0) }
        return parts.contains(nil) || parts.isEmpty ? nil : parts.compactMap { $0 }
    }

    private static func stamp(of app: String) -> [Int]? {
        var info = stat()
        guard stat(app + "/" + AppPrograms.main, &info) == 0 else { return nil }
        return [Int(info.st_size), info.st_mtimespec.tv_sec]
    }

    /// Never leaves a half copy in place, and only puts a genuine guiport there.
    private static func replace(_ app: String, with source: String, in folder: String, isGenuine: (String) -> Bool) -> Bool {
        let files = FileManager.default
        try? files.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(folder + "/lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { return false }
        defer { close(lock) }
        while flock(lock, LOCK_EX) != 0 { guard errno == EINTR else { return false } }
        // Another process may just have done it.
        if isCurrent(app, source) { return true }

        // Nobody else writes here while the lock is held, so this is left over.
        let new = folder + "/new.app"
        try? files.removeItem(atPath: new)
        defer { try? files.removeItem(atPath: new) }
        guard (try? files.copyItem(atPath: source, toPath: new)) != nil, isGenuine(new) else { return false }
        // Swapping keeps a program in place at every moment.
        return renamex_np(new, app, UInt32(RENAME_SWAP)) == 0 || rename(new, app) == 0
    }

    /// Intact, and signed by guiport's developer.
    static func isGenuine(_ app: String) -> Bool {
        var code: SecStaticCode?, rule: SecRequirement?
        let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: app) as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess else { return false }
        return SecStaticCodeCheckValidity(code, strict, rule) == errSecSuccess
    }
}
