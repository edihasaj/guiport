#if os(macOS)
import Darwin
import Foundation
import GuiportCore
import Security

/// Puts the program launchd runs as root where only root can change it.
///
/// A release is an app bundle, and macOS kills its program when it runs outside
/// that bundle, because the signature covers `Info.plist` and the resources. So
/// the whole bundle is copied. A bare development build has no bundle.
public enum UnlockProgram {
    /// Copies the running guiport. `source` is its executable, whose folder the
    /// user may be able to write to, so the copy is checked, not the source.
    public static func install(from source: URL, root: UnlockRoot, isRunningProgram: (URL) -> Bool = isRunningProgram) throws {
        try remove(root: root)
        do {
            let files = try files(of: source)
            // Private until checked: a swapped folder in the source could make
            // root copy a file that the user may not read.
            for file in files {
                try UnlockStorage.writeSecure(root.helperApp.appendingPathComponent(file.path), data: read(file.source), mode: 0o600, root: root.root)
            }
            guard isRunningProgram(root.helperBinary) else { throw UnlockStorageError.notThisProgram }
            for file in files where chmod(root.helperApp.appendingPathComponent(file.path).path, file.executable ? 0o755 : 0o644) != 0 {
                throw UnlockStorageError.io("chmod \(file.path): \(errno)")
            }
        } catch {
            try? remove(root: root)
            throw error
        }
    }

    public static func remove(root: UnlockRoot) throws {
        var info = stat()
        guard lstat(root.helperApp.path, &info) == 0 else { return }
        // Only root can write here, so this is what setup has put there.
        try UnlockStorage.verify(root.helperApp, root: root.root)
        try FileManager.default.removeItem(at: root.helperApp)
    }

    private struct File { let source: URL, path: String, executable: Bool }

    private static func files(of executable: URL) throws -> [File] {
        let contents = executable.deletingLastPathComponent().deletingLastPathComponent()
        guard executable.deletingLastPathComponent().lastPathComponent == "MacOS", contents.lastPathComponent == "Contents" else {
            return [File(source: executable, path: UnlockRoot.programPath, executable: true)]
        }
        return try FileManager.default.subpathsOfDirectory(atPath: contents.path).sorted().compactMap { path in
            let url = contents.appendingPathComponent(path)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw UnlockStorageError.io("stat \(url.path): \(errno)") }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: return nil
            case S_IFREG: return File(source: url, path: "Contents/" + path, executable: info.st_mode & 0o100 != 0)
            default: throw UnlockStorageError.unsafePath("\(url.path) is not a regular file")
            }
        }
    }

    private static func read(_ url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw UnlockStorageError.io("open \(url.path): \(errno)") }
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: true).readToEnd() ?? Data()
    }

    /// The copy is intact, and it is the code this process runs: the kernel
    /// knows the hash of a running program, whatever is on disk by now.
    public static func isRunningProgram(_ copy: URL) -> Bool {
        var code: SecStaticCode?, information: CFDictionary?, running: SecCode?, requirement: SecRequirement?
        let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCreateWithPath(copy as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, strict, nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, [], &information) == errSecSuccess,
              let hash = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return false }
        let text = "cdhash H\"" + hash.map { String(format: "%02x", $0) }.joined() + "\""
        return SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess
            && SecCodeCopySelf([], &running) == errSecSuccess && running != nil
            && SecCodeCheckValidity(running!, [], requirement) == errSecSuccess
    }
}
#endif
