#if os(macOS)
import Foundation
import GuiportCore
import IOKit

/// What the helper asks macOS before and while it unlocks. Closures, so tests
/// can play a Mac.
public struct UnlockChecks: Sendable {
    /// The user at the screen and whether it is locked; `nil` if unknown.
    public var console: @Sendable () -> (uid: UInt32, locked: Bool)?
    /// Screen Sharing viewers connected to this Mac; `nil` if unknown.
    public var viewers: @Sendable () -> Int?

    public init(console: @escaping @Sendable () -> (uid: UInt32, locked: Bool)?, viewers: @escaping @Sendable () -> Int?) {
        self.console = console; self.viewers = viewers
    }

    public static let real = UnlockChecks(console: readConsole, viewers: countViewers)

    /// A root daemon has no login session, so `CGSessionCopyCurrentDictionary`
    /// tells it nothing. The IORegistry has the same facts for everyone.
    @Sendable private static func readConsole() -> (uid: UInt32, locked: Bool)? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [[String: Any]]
        return users.flatMap(UnlockWire.consoleUser(in:))
    }

    @Sendable private static func countViewers() -> Int? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
        process.arguments = ["-an", "-p", "tcp"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return UnlockWire.viewerCount(netstat: String(decoding: output, as: UTF8.self))
    }
}

public enum UnlockHelperPlist {
    public static let label = "com.guiport.unlock-helper"
    /// Runs only the copy that root owns, never the one in Homebrew's folder.
    public static func dictionary(root: UnlockRoot) -> [String: Any] {
        ["Label": label, "ProgramArguments": [root.helperBinary.path, "unlock-helper"],
         "RunAtLoad": true, "KeepAlive": true, "ProcessType": "Interactive"]
    }
}
#endif
