import ArgumentParser
import Foundation
import GuiportCore

#if canImport(GuiportMacAdapter)
import GuiportMacAdapter
#endif

/// `guiport guard start|stop|status` — run the Aqua daemon with every
/// display shielded, foreign input swallowed, and a real lock on touch.
enum GuardEmit {
    static func print(_ obj: [String: Any], pretty: Bool) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: d, encoding: .utf8) else { return }
        Swift.print(s)
    }
}

struct GuardCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "guard",
        abstract: "Guarded session: shield displays, swallow foreign input, lock on touch.",
        subcommands: [Start.self, Stop.self, Status.self]
    )

    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Start a guarded session.")
        @Option(name: .long, help: "Maximum guard duration in minutes (1...480, default 60).")
        var maxMinutes: Int = GuardConfig.defaultMaxMinutes
        @Flag(name: .long, help: "Unlock the Mac first if it is locked. Needs `guiport unlock setup` once.")
        var unlock = false
        @OptionGroup var output: OutputOption

        mutating func validate() throws {
            if !(1...GuardConfig.maxMaxMinutes).contains(maxMinutes) {
                throw ValidationError("--max-minutes must be between 1 and \(GuardConfig.maxMaxMinutes)")
            }
        }

        func run() async throws {
            #if canImport(GuiportMacAdapter)
            let unlocking = GuardSession.isLocked()
            if unlocking, !unlock { throw GuiportError.screenLocked() }
            guard SessionBridge.isDaemonRunning() else { throw GuiportError.guardDaemonUnreachable() }
            guard Adapter.current.isAccessibilityTrusted() else {
                throw GuiportError(code: "ax_not_trusted",
                                   message: "Accessibility permission required for the guard event tap",
                                   hint: "Grant Accessibility to guiport, then retry `guiport guard start`.")
            }
            var reply = try SessionBridge.sendReturning(["op": "guard_start", "maxMinutes": maxMinutes, "unlock": unlocking])
            if unlocking {
                // The daemon gives up by itself before this does.
                let deadline = Date().addingTimeInterval(45)
                while reply["unlock"] as? String == "unlocking", Date() < deadline {
                    try await Task.sleep(nanoseconds: 100_000_000)
                    reply = try SessionBridge.sendReturning(["op": "guard_status"])
                }
                guard reply["guarded"] as? Bool == true else {
                    throw GuiportError(code: (reply["unlock_code"] ?? reply["code"]) as? String ?? "unlock_failed",
                                       message: (reply["unlock_error"] ?? reply["error"]) as? String ?? "the Mac could not be unlocked")
                }
            }
            GuardEmit.print(reply, pretty: output.pretty)
            #else
            throw GuiportError(code: "unsupported", message: "guard is macOS-only")
            #endif
        }
    }

    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Stop the guard (locks unless --keep-unlocked).")
        @Flag(name: .long, help: "Tear down the guard without locking the session.")
        var keepUnlocked: Bool = false
        @OptionGroup var output: OutputOption

        func run() async throws {
            #if canImport(GuiportMacAdapter)
            guard SessionBridge.isDaemonRunning() else { throw GuiportError.guardDaemonUnreachable() }
            let reply = try SessionBridge.sendReturning(["op": "guard_stop", "keepUnlocked": keepUnlocked])
            GuardEmit.print(reply, pretty: output.pretty)
            #else
            throw GuiportError(code: "unsupported", message: "guard is macOS-only")
            #endif
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Report guard state.")
        @OptionGroup var output: OutputOption

        func run() async throws {
            #if canImport(GuiportMacAdapter)
            if let reply = SessionBridge.guardStatus() {
                GuardEmit.print(reply, pretty: output.pretty)
            } else {
                GuardEmit.print(["ok": true, "guarded": false, "state": "idle",
                      "locked": GuardSession.isLocked(), "daemon_running": false], pretty: output.pretty)
            }
            #else
            GuardEmit.print(["ok": true, "guarded": false, "state": "idle", "daemon_running": false], pretty: output.pretty)
            #endif
        }
    }
}

/// Hidden watchdog: locks the Mac when the daemon dies or stops responding.
/// See `WatchdogProtocol`.
struct GuardWatchdogCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "guard-watchdog", abstract: "Watchdog for the guard daemon.",
        shouldDisplay: false)
    func run() async throws {
        #if canImport(GuiportMacAdapter)
        // launchd kills the daemon's whole process group when the daemon dies,
        // so leave that group, and ignore the signals sent to stop the daemon.
        if setsid() == -1 { _ = setpgid(0, 0) }
        for sig in [SIGTERM, SIGINT, SIGHUP] { signal(sig, SIG_IGN) }
        var link = WatchdogProtocol()
        while true {
            var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(WatchdogProtocol.patience * 1000))
            if ready < 0, errno == EINTR { continue }
            switch link.received(ready > 0 ? FileHandle.standardInput.availableData : nil) {
            case .keepWatching: continue
            case .exitClean: return
            case .lockNow: GuardLocker.lockBlocking(); return
            }
        }
        #endif
    }
}
