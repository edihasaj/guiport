#if os(macOS)
import Foundation
import CryptoKit
import Darwin

/// Where every unlock-helper file lives. `root` is `/` in production; tests
/// point it at a temp directory so no root is needed. All path checks use
/// lstat per component so a swapped symlink is never trusted.
public struct UnlockRoot {
    public let root: URL
    public init(root: URL = URL(fileURLWithPath: "/")) { self.root = root }
    public var helperBinary: URL { root.appendingPathComponent("Library/PrivilegedHelperTools/com.guiport.unlock-helper") }
    public var plist: URL { root.appendingPathComponent("Library/LaunchDaemons/com.guiport.unlock-helper.plist") }
    public var supportDir: URL { root.appendingPathComponent("Library/Application Support/guiport-unlock") }
    public var config: URL { supportDir.appendingPathComponent("config.json") }
    public var credential: URL { supportDir.appendingPathComponent("credential") }
    public var socketDir: URL { root.appendingPathComponent("private/var/run/guiport-unlock") }
    public var socket: URL { socketDir.appendingPathComponent("helper.sock") }
}

public struct UnlockConfig: Codable, Equatable, Sendable {
    public var uid: UInt32
    public var user: String
    public var enabled: Bool
    public var version: String
    /// Typed passwords in a row that did not unlock the Mac. Kept on disk, so
    /// a restarted helper goes on counting.
    public var failedUnlocks: Int?
    public init(uid: UInt32, user: String, enabled: Bool, version: String) {
        self.uid = uid; self.user = user; self.enabled = enabled; self.version = version
    }
}

public enum UnlockStorageError: Error, Equatable {
    case notRoot, unsafePath(String), missing, badConfig, hashMismatch, io(String)
}

public enum UnlockStorage {
    /// Owner expected for root-owned paths; tests pass their own uid.
    public static var expectedOwner: uid_t { getuid() == 0 ? 0 : getuid() }

    public static func components(of url: URL) -> [String] {
        url.path.split(separator: "/").map(String.init)
    }

    /// Refuse symlinks, wrong owners, and group/world-writable parents.
    /// Leaf mode is checked by the caller when it matters.
    public static func verify(_ url: URL, expectedOwner: uid_t = expectedOwner,
                              leafMode: mode_t? = nil, leafOwner: uid_t? = nil,
                              root: URL = URL(fileURLWithPath: "/")) throws {
        let parts = components(of: url)
        // Components above the injectable root are system dirs owned by
        // root; components at/below it must match expectedOwner. This lets
        // tests use /private/tmp (root-owned ancestors) as a fake root.
        let rootParts = root.path == "/" ? [] : components(of: root)
        var current = "/"
        for (index, part) in parts.enumerated() {
            current = current == "/" ? "/\(part)" : "\(current)/\(part)"
            var st = stat()
            guard lstat(current, &st) == 0 else {
                throw UnlockStorageError.unsafePath("cannot stat \(current)")
            }
            guard st.st_mode & S_IFMT != S_IFLNK else {
                throw UnlockStorageError.unsafePath("\(current) is a symlink")
            }
            let isLeaf = index == parts.count - 1
            // The root directory itself belongs to the caller (tests own
            // their fake root); only strict ancestors are system-owned.
            let belowRoot = rootParts.isEmpty || index >= rootParts.count - 1
            let wantOwner = isLeaf ? (leafOwner ?? (belowRoot ? expectedOwner : 0)) : (belowRoot ? expectedOwner : 0)
            guard st.st_uid == wantOwner else {
                throw UnlockStorageError.unsafePath("\(current) has wrong owner")
            }
            if !isLeaf, st.st_mode & S_IFMT != S_IFDIR {
                throw UnlockStorageError.unsafePath("\(current) is not a directory")
            }
            // Parents below the root must be root-only writable, or a user
            // could swap files. System ancestors (e.g. /private/tmp, 1777)
            // are trusted by ownership alone.
            if !isLeaf, belowRoot, st.st_mode & 0o022 != 0 {
                throw UnlockStorageError.unsafePath("\(current) is group/world writable")
            }
            if isLeaf, let leafMode, st.st_mode & 0o7777 != leafMode {
                throw UnlockStorageError.unsafePath("\(current) has mode \(String(st.st_mode & 0o7777, radix: 8))")
            }
        }
    }

    private static func makeDir(_ url: URL, mode: mode_t, expectedOwner: uid_t, root: URL = URL(fileURLWithPath: "/")) throws {
        try? verify(url, expectedOwner: expectedOwner, root: root)
        if FileManager.default.fileExists(atPath: url.path) { try verify(url, expectedOwner: expectedOwner, root: root); return }
        // Create parents first (0755, root-owned), then the leaf with its mode.
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try makeDir(parent, mode: 0o755, expectedOwner: expectedOwner, root: root)
        }
        guard mkdir(url.path, mode) == 0 || errno == EEXIST else {
            throw UnlockStorageError.io("mkdir \(url.path): \(errno)")
        }
        try verify(url, expectedOwner: expectedOwner, root: root)
    }

    /// Write via a fresh O_EXCL temp sibling, then rename into place so a
    /// reader never sees a partial or user-writable file. Mode is set on the
    /// open fd, before the rename, so no window exposes wrong permissions.
    public static func writeSecure(_ url: URL, data: Data, mode: mode_t,
                                   expectedOwner: uid_t = expectedOwner,
                                   parentMode: mode_t = 0o755,
                                   root: URL = URL(fileURLWithPath: "/")) throws {
        let parent = url.deletingLastPathComponent()
        try makeDir(parent, mode: parentMode, expectedOwner: expectedOwner, root: root)
        let tmp = parent.appendingPathComponent(".\(url.lastPathComponent).tmp.\(getpid())")
        let fd = open(tmp.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, mode)
        guard fd >= 0 else { throw UnlockStorageError.io("open temp \(tmp.path): \(errno)") }
        var placed = false
        defer { close(fd); if !placed { unlink(tmp.path) } } // may hold the password
        guard fchmod(fd, mode) == 0 else { throw UnlockStorageError.io("fchmod: \(errno)") }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = write(fd, base.advanced(by: off), raw.count - off)
                guard n > 0 else { throw UnlockStorageError.io("write: \(errno)") }
                off += n
            }
        }
        guard fsync(fd) == 0 else { throw UnlockStorageError.io("fsync: \(errno)") }
        guard rename(tmp.path, url.path) == 0 else { throw UnlockStorageError.io("rename: \(errno)") }
        placed = true
        try verify(url, expectedOwner: expectedOwner, leafMode: mode, root: root)
    }

    public static func writeText(_ url: URL, _ text: String, mode: mode_t,
                                 expectedOwner: uid_t = expectedOwner,
                                 root: URL = URL(fileURLWithPath: "/")) throws {
        try writeSecure(url, data: Data(text.utf8), mode: mode, expectedOwner: expectedOwner, root: root)
    }

    /// Copy the running binary to the root-owned path, then hash-compare.
    public static func installBinary(from source: URL, root: UnlockRoot,
                                     expectedOwner: uid_t = expectedOwner) throws {
        let sourceData: Data
        do { sourceData = try Data(contentsOf: source) } catch {
            throw UnlockStorageError.io("read source binary: \(error)")
        }
        try writeSecure(root.helperBinary, data: sourceData, mode: 0o755, expectedOwner: expectedOwner, root: root.root)
        let installed = try Data(contentsOf: root.helperBinary)
        guard sha256(sourceData) == sha256(installed) else {
            try? FileManager.default.removeItem(atPath: root.helperBinary.path)
            throw UnlockStorageError.hashMismatch
        }
        try verify(root.helperBinary, expectedOwner: expectedOwner, leafMode: 0o755, root: root.root)
    }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func readConfig(root: UnlockRoot, expectedOwner: uid_t = expectedOwner) throws -> UnlockConfig {
        try verify(root.config, expectedOwner: expectedOwner, leafMode: 0o600, root: root.root)
        guard let data = try? Data(contentsOf: root.config),
              let cfg = try? JSONDecoder().decode(UnlockConfig.self, from: data) else {
            throw UnlockStorageError.badConfig
        }
        return cfg
    }

    public static func writeConfig(_ cfg: UnlockConfig, root: UnlockRoot,
                                   expectedOwner: uid_t = expectedOwner) throws {
        let data = try JSONEncoder().encode(cfg)
        try writeSecure(root.config, data: data, mode: 0o600, expectedOwner: expectedOwner,
                        parentMode: 0o700, root: root.root)
    }

    /// `enabled` is the only mutable config field; refusal sets it false.
    public static func setEnabled(_ enabled: Bool, root: UnlockRoot,
                                  expectedOwner: uid_t = expectedOwner) throws {
        var cfg = try readConfig(root: root, expectedOwner: expectedOwner)
        cfg.enabled = enabled
        cfg.failedUnlocks = nil
        try writeConfig(cfg, root: root, expectedOwner: expectedOwner)
    }

    /// The second failure in a row turns unlocking off.
    public static func noteUnlock(succeeded: Bool, root: UnlockRoot, expectedOwner: uid_t = expectedOwner) throws {
        var cfg = try readConfig(root: root, expectedOwner: expectedOwner)
        if succeeded, cfg.failedUnlocks == nil { return }
        cfg.failedUnlocks = succeeded ? nil : (cfg.failedUnlocks ?? 0) + 1
        if (cfg.failedUnlocks ?? 0) >= 2 { cfg.enabled = false; cfg.failedUnlocks = nil }
        try writeConfig(cfg, root: root, expectedOwner: expectedOwner)
    }

    public static func writeCredential(_ password: String, root: UnlockRoot,
                                       expectedOwner: uid_t = expectedOwner) throws {
        var bytes = [UInt8](password.utf8)
        defer { for i in bytes.indices { bytes[i] = 0 } }
        try writeSecure(root.credential, data: Data(bytes), mode: 0o600,
                        expectedOwner: expectedOwner, parentMode: 0o700, root: root.root)
        excludeFromTimeMachine(root.credential)
    }

    public static func readCredential(root: UnlockRoot, expectedOwner: uid_t = expectedOwner) throws -> String {
        try verify(root.credential, expectedOwner: expectedOwner, leafMode: 0o600, root: root.root)
        let data = try Data(contentsOf: root.credential)
        var bytes = [UInt8](data)
        defer { for i in bytes.indices { bytes[i] = 0 } }
        guard let s = String(bytes: bytes, encoding: .utf8) else { throw UnlockStorageError.badConfig }
        return s
    }

    private static func excludeFromTimeMachine(_ url: URL) {
        var url = url, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    public static func hasCredential(root: UnlockRoot) -> Bool { access(root.credential.path, F_OK) == 0 }

    /// After macOS refused it. Only another setup brings unlocking back.
    public static func forgetCredential(root: UnlockRoot) {
        unlink(root.credential.path)
        try? setEnabled(false, root: root)
    }

    public static func installPlist(_ dict: [String: Any], root: UnlockRoot,
                                    expectedOwner: uid_t = expectedOwner) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try writeSecure(root.plist, data: data, mode: 0o644, expectedOwner: expectedOwner, root: root.root)
    }

    /// `/private/var/run` belongs to root but its group may write to it, so the
    /// general check refuses it. Only our own directory matters here: it must
    /// be a real directory that nobody but the helper's owner can change.
    public static func prepareSocketDirectory(root: UnlockRoot) throws {
        let path = root.socketDir.path
        var info = stat()
        guard mkdir(path, 0o755) == 0 || errno == EEXIST, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == expectedOwner, info.st_mode & 0o022 == 0 else {
            throw UnlockStorageError.unsafePath(path)
        }
    }

    /// Deletes exactly the design's files. `unlink` and `rmdir` never follow a
    /// link at the end of a path, and `rmdir` keeps a directory that holds
    /// anything we did not put there.
    public static func removeAll(root: UnlockRoot) throws {
        for file in [root.plist, root.socket, root.credential, root.config, root.helperBinary]
        where unlink(file.path) != 0 && errno != ENOENT {
            throw UnlockStorageError.io("remove \(file.path): \(errno)")
        }
        for directory in [root.supportDir, root.socketDir] where rmdir(directory.path) != 0 && errno != ENOENT {
            throw UnlockStorageError.io("remove \(directory.path): \(errno)")
        }
    }
}
#endif
