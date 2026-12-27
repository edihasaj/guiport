#if os(macOS)
import Darwin
import Foundation
import GuiportCore
import OpenDirectory

/// The commands behind `guiport unlock`. Everything but `status` runs as root.
public enum UnlockInstaller {
    private static func error(_ code: String, _ message: String, hint: String? = nil) -> GuiportError {
        GuiportError(code: code, message: message, hint: hint)
    }

    // MARK: - Setup

    public static func checkScreenSharing() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(5900).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else {
            throw error(UnlockWire.Failure.screenSharingOff.rawValue, "Screen Sharing is off on this Mac",
                        hint: "Turn it on in System Settings > General > Sharing, then run setup again.")
        }
    }

    public static func askPassword(user: String) throws -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        defer { memset_s(&buffer, buffer.count, 0, buffer.count) }
        // The terminal itself, echo off, restored even after Control-C.
        guard readpassphrase("Mac login password for \(user): ", &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else {
            throw error("unlock_no_terminal", "setup asks for the password and needs a terminal",
                        hint: "Run it in Terminal, or pass --password-stdin.")
        }
        return String(cString: buffer)
    }

    public static func passwordFromStandardInput() throws -> String {
        guard let line = readLine(strippingNewline: true) else { throw error("unlock_no_password", "no password on standard input") }
        return line
    }

    /// The check asks the account database. Signing in to Screen Sharing would
    /// also test it, but macOS locks the Mac when that connection closes.
    static func check(user: String, password: String) throws {
        guard !password.isEmpty, password.utf8.count < 64, password.utf8.allSatisfy({ (32...126).contains($0) }) else {
            throw error("unlock_unsupported_password",
                        "guiport can only type passwords of 1 to 63 characters from the US keyboard")
        }
        do {
            let node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication))
            try node.record(withRecordType: kODRecordTypeUsers, name: user, attributes: nil).verifyPassword(password)
        } catch {
            throw self.error(UnlockWire.Failure.passwordRefused.rawValue, "that is not the login password of \(user)")
        }
    }

    public static func install(uid: UInt32, user: String, password: String) throws {
        try check(user: user, password: password)
        guard let binary = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw error("unlock_setup_failed", "cannot find the guiport binary")
        }
        let root = UnlockRoot()
        stopHelper()
        do {
            try UnlockStorage.installBinary(from: binary, root: root)
            try UnlockStorage.writeCredential(password, root: root)
            try UnlockStorage.writeConfig(UnlockConfig(uid: uid, user: user, enabled: true, version: Guiport.version), root: root)
            try UnlockStorage.installPlist(UnlockHelperPlist.dictionary(root: root), root: root)
            try startHelper(root)
        } catch {
            // Leave no password behind when setup did not finish.
            stopHelper()
            try? UnlockStorage.removeAll(root: root)
            throw self.error("unlock_setup_failed", "setup was undone: \(error)")
        }
    }

    // MARK: - On, off, remove, status

    public static func setEnabled(_ enabled: Bool) throws {
        let root = UnlockRoot()
        guard UnlockStorage.hasCredential(root: root) else {
            throw error(UnlockWire.Failure.notSetUp.rawValue, UnlockWire.Failure.notSetUp.message)
        }
        try UnlockStorage.setEnabled(enabled, root: root)
        // Stopping the helper ends a running session, which locks the Mac.
        stopHelper()
        try startHelper(root)
    }

    public static func remove() throws {
        stopHelper()
        try UnlockStorage.removeAll(root: UnlockRoot())
    }

    /// Asks the helper, because only root can read its files.
    public static func status() -> [String: Any] {
        let root = UnlockRoot()
        let installed = access(root.plist.path, F_OK) == 0
        guard let socket = UnlockSocket.connect(path: root.socket.path), socket.send(UnlockWire.encode(.status)),
              case .line(let line) = socket.readLine(timeout: 3),
              var reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return ["ok": true, "set_up": installed, "enabled": false, "active": false, "helper_running": false]
        }
        reply["set_up"] = installed
        reply["helper_running"] = true
        return reply
    }

    // MARK: - launchd

    private static func startHelper(_ root: UnlockRoot) throws {
        // launchd needs a moment to let go of the old job.
        for attempt in 1...10 {
            if launchctl("bootstrap", "system", root.plist.path) { break }
            guard attempt < 10 else { throw UnlockStorageError.io("launchd did not accept the helper") }
            usleep(300_000)
        }
        for _ in 0..<50 {
            if access(root.socket.path, F_OK) == 0 { return }
            usleep(100_000)
        }
        throw UnlockStorageError.io("the helper did not start")
    }

    private static func stopHelper() {
        guard launchctl("bootout", "system/\(UnlockHelperPlist.label)") else { return }
        unlink(UnlockRoot().socket.path)
    }

    private static func launchctl(_ arguments: String...) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    public static func runHelper() throws {
        guard geteuid() == 0 else { throw error("unlock_needs_root", "launchd runs this helper as root") }
        signal(SIGPIPE, SIG_IGN)
        try UnlockHelperServer(connector: makeConnector()).run()
    }

    /// Replaced by `ScreenSharingClient` when both branches are merged.
    private static func makeConnector() -> UnlockConnecting { MissingConnector() }
    private struct MissingConnector: UnlockConnecting {
        func connect(user: String, password: String) throws -> UnlockConnection { throw UnlockError.screenSharingOff }
    }
}
#endif
