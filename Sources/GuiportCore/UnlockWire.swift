import Foundation

/// Messages between the agent daemon and the unlock helper: one JSON object
/// per line. No reply can carry the password. See `docs/unlock-design.md`.
public enum UnlockWire {
    public static let maxLine = 4096

    public enum Request: String, Equatable, Sendable { case status, unlock, guarded }

    public enum Reply: Equatable, Sendable {
        case status(enabled: Bool, active: Bool)
        case typed
        case holding
        case failure(Failure)
    }

    public enum Failure: String, Equatable, Sendable, CaseIterable {
        case notSetUp = "unlock_not_set_up"
        case disabled = "unlock_disabled"
        case busy = "unlock_busy"
        case viewerConnected = "unlock_viewer_connected"
        case notLocked = "unlock_not_locked"
        case notConsoleUser = "unlock_not_console_user"
        case screenSharingOff = "unlock_screen_sharing_off"
        case passwordRefused = "unlock_password_refused"
        /// Only from the daemon, before it asks the helper.
        case personPresent = "unlock_person_present"
        case failed = "unlock_failed"

        public var message: String {
            switch self {
            case .notSetUp: return "unlocking is not set up on this Mac; run `sudo guiport unlock setup`"
            case .disabled: return "unlocking is turned off; run `sudo guiport unlock on`"
            case .busy: return "another agent session is already using the unlocked Mac"
            case .viewerConnected: return "somebody is connected with Screen Sharing"
            case .notLocked: return "the Mac is not locked"
            case .notConsoleUser: return "another user is logged in at the screen"
            case .screenSharingOff: return "Screen Sharing is off; turn it on in System Settings > General > Sharing"
            case .passwordRefused: return "macOS refused the saved password; run `sudo guiport unlock setup` again"
            case .personPresent: return "somebody has just used this Mac; agents may unlock it 2 minutes after the last touch"
            case .failed: return "the Mac could not be unlocked; the unlock helper's log has the reason"
            }
        }
    }

    public static func request(from line: Data) -> Request? {
        guard line.count <= maxLine,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let op = object["op"] as? String else { return nil }
        return Request(rawValue: op)
    }

    public static func encode(_ request: Request) -> Data { Data("{\"op\":\"\(request.rawValue)\"}\n".utf8) }

    public static func encode(_ reply: Reply) -> Data {
        let object: [String: Any]
        switch reply {
        case .status(let enabled, let active):
            object = ["ok": true, "enabled": enabled, "active": active, "version": Guiport.version]
        case .typed: object = ["ok": true, "event": "typed"]
        case .holding: object = ["ok": true, "event": "holding"]
        case .failure(let failure): object = ["ok": false, "code": failure.rawValue, "error": failure.message]
        }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{\"ok\":false}".utf8)
        return data + Data([0x0A])
    }

    /// Counts viewers in `netstat -an -p tcp` output: established connections
    /// whose *local* port is 5900. The remote column is ignored, because this
    /// Mac may itself be viewing another one.
    public static func viewerCount(netstat: String) -> Int {
        netstat.split(whereSeparator: \.isNewline).filter { line in
            let columns = line.split(whereSeparator: \.isWhitespace)
            return columns.count >= 6 && columns[0].hasPrefix("tcp") && columns[3].hasSuffix(".5900")
                && columns[5] == "ESTABLISHED"
        }.count
    }

    /// Reads the IORegistry's `IOConsoleUsers`. `nil` means no one is at the
    /// screen or the data is not understood, which must refuse an unlock.
    /// macOS leaves the lock key out while the screen is unlocked.
    public static func consoleUser(in users: [[String: Any]]) -> (uid: UInt32, locked: Bool)? {
        guard let user = users.first(where: { ($0["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue == true }),
              let uid = (user["kCGSSessionUserIDKey"] as? NSNumber)?.uint32Value else { return nil }
        return (uid, (user["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false)
    }
}
