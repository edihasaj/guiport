import Foundation

/// Whether the console session is usable for screen work. `guarded` means a
/// guard is active (shield up, foreign input swallowed) but the session is
/// not yet locked, so guiport's own tagged input still reaches apps.
public enum SessionState: String, Sendable, Equatable {
    case unlocked, locked, guarded
}

public extension GuiportError {
    static func screenLocked() -> GuiportError {
        GuiportError(code: "screen_locked",
                     message: "the Mac session is locked",
                     hint: "Unlock the session, then re-run. If a guard is active, run `guiport guard stop` (or let it lock) first.")
    }
    static func guardDaemonUnreachable() -> GuiportError {
        GuiportError(code: "guard_daemon_unreachable",
                     message: "Aqua input agent not reachable",
                     hint: "install the Aqua input agent with `guiport agent install`, then retry `guiport guard start`.")
    }
}

/// Validated `guard start` options.
public struct GuardConfig: Equatable, Sendable {
    public static let defaultMaxMinutes = 60
    public static let maxMaxMinutes = 480
    public let maxMinutes: Int
    public init(maxMinutes: Int = defaultMaxMinutes) throws {
        guard (1...Self.maxMaxMinutes).contains(maxMinutes) else {
            throw GuiportError(code: "guard_bad_max_minutes",
                               message: "--max-minutes must be between 1 and \(Self.maxMaxMinutes)",
                               hint: "Use a value between 1 and \(Self.maxMaxMinutes); the default is \(Self.defaultMaxMinutes).")
        }
        self.maxMinutes = maxMinutes
    }
}

// MARK: - Guard state machine (pure, testable)

public enum GuardState: String, Sendable, Equatable { case idle, guarded, locking }

public enum GuardEffect: Equatable, Sendable {
    case showShield, hideShield, startTap, stopTap
    case acquirePowerAssertion, releasePowerAssertion
    case lockNow(reason: String)
    case spawnWatchdog, stopWatchdogClean
    case reject(code: String, message: String)
}

public enum GuardEvent: Equatable, Sendable {
    case start(GuardConfig)
    case tick(now: TimeInterval)
    case foreignInput
    case tapDisabled(reEnabled: Bool)
    case displayUncovered
    case daemonSignal
    case stop(keepUnlocked: Bool)
    case watchdogDied
    case lockVerified
}

/// Pure fail-closed state machine for `guiport guard`. The daemon owns the
/// side effects (windows, tap, power assertion, real lock); it asks this
/// machine what to do and then performs the returned effects. Every path
/// out of `.guarded` that is not an explicit clean stop locks.
public struct GuardMachine: Equatable, Sendable {
    public private(set) var state: GuardState = .idle
    public private(set) var startedAt: TimeInterval?
    public private(set) var deadline: TimeInterval?

    public init() {}

    public mutating func handle(_ event: GuardEvent, now: TimeInterval) -> [GuardEffect] {
        switch event {
        case .start(let cfg):
            guard state == .idle else {
                return [.reject(code: "guard_already_active", message: "a guard is already active")]
            }
            state = .guarded
            startedAt = now
            deadline = now + TimeInterval(cfg.maxMinutes * 60)
            return [.showShield, .startTap, .acquirePowerAssertion, .spawnWatchdog]
        case .tick:
            guard state == .guarded, let d = deadline, now >= d else { return [] }
            return lock("max_time")
        case .foreignInput: return lock("foreign_input")
        case .tapDisabled(let reEnabled): return reEnabled ? [] : lock("tap_disabled")
        case .displayUncovered: return lock("display_uncovered")
        case .daemonSignal: return lock("daemon_signal")
        case .watchdogDied: return lock("watchdog_died")
        case .stop(let keepUnlocked):
            guard state != .idle else {
                return [.reject(code: "guard_not_active", message: "no guard is active")]
            }
            // Also accepted while locking: if macOS refuses to lock, this is
            // the only way to give the display and keyboard back.
            return keepUnlocked ? release() : lock("stop_requested")
        case .lockVerified:
            guard state == .locking else { return [] }
            return release()
        }
    }

    /// Shield, tap and power assertion all stay in place until the lock is
    /// verified, so nothing is visible and no local input lands in between.
    private mutating func lock(_ reason: String) -> [GuardEffect] {
        guard state == .guarded else { return [] }
        state = .locking
        return [.lockNow(reason: reason)]
    }

    private mutating func release() -> [GuardEffect] {
        state = .idle; startedAt = nil; deadline = nil
        return [.stopWatchdogClean, .stopTap, .hideShield, .releasePowerAssertion]
    }

    /// True when a screen-needing command must fail fast with `screen_locked`.
    public static func blocksScreenWork(_ state: SessionState) -> Bool { state == .locked }
}

// MARK: - Event classification

public enum GuardEventDecision: Equatable, Sendable {
    case passThrough
    case swallowAndLock(reason: String)
}

/// Describes one intercepted event. `sourcePID` is `nil` when the platform
/// did not report a source pid for the event.
public struct GuardEventDescriptor: Equatable, Sendable {
    public let tagged: Bool
    public let sourcePID: Int32?
    public init(tagged: Bool, sourcePID: Int32?) {
        self.tagged = tagged; self.sourcePID = sourcePID
    }
}

/// An event passes only when guiport tagged it. When the OS reports a source
/// pid, it must also be this (daemon) process. This is deliberately *not* a
/// security boundary against malicious code already running as the user:
/// such code can read this constant and tag its own events. See SECURITY.md.
public func classifyGuardEvent(_ event: GuardEventDescriptor, ownPID: Int32) -> GuardEventDecision {
    guard event.tagged else { return .swallowAndLock(reason: "untagged_input") }
    if let pid = event.sourcePID, pid != ownPID {
        return .swallowAndLock(reason: "foreign_pid")
    }
    return .passThrough
}

// MARK: - Watchdog decision

public enum WatchdogAction: Equatable, Sendable { case exitClean, lockNow }

/// The watchdog holds the write end of a pipe from the daemon. EOF with a
/// clean-stop line means the daemon stopped on purpose; EOF without it
/// means the daemon died.
public func watchdogAction(onEOF cleanStopLineReceived: Bool) -> WatchdogAction {
    cleanStopLineReceived ? .exitClean : .lockNow
}

// MARK: - App resolution (pid: + window preference)

public struct AppCandidate: Equatable, Sendable {
    public let name: String
    public let bundleId: String?
    public let pid: Int32
    public let windowCount: Int
    public let windowTitles: [String]
    public init(name: String, bundleId: String?, pid: Int32, windowCount: Int, windowTitles: [String] = []) {
        self.name = name; self.bundleId = bundleId; self.pid = pid
        self.windowCount = windowCount; self.windowTitles = windowTitles
    }
}

public enum AppResolution {
    /// Parse `pid:<n>` (case-insensitive). Returns nil for ordinary names.
    public static func parsePID(_ value: String) -> Int32? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("pid:") else { return nil }
        guard let n = Int32(trimmed.dropFirst(4)), n > 0 else { return nil }
        return n
    }

    /// Resolve by name/bundle-id, preferring (in order) a candidate whose
    /// window titles match `--window`, then one with windows, then the
    /// first match in input order. `pid:<n>` matches by pid exactly.
    public static func resolve(candidates: [AppCandidate], name: String?, windowTitle: String?) throws -> AppCandidate {
        if let name, let pid = parsePID(name) {
            guard let hit = candidates.first(where: { $0.pid == pid }) else {
                throw GuiportError(code: "app_not_found", message: "no running app with pid \(pid)", hint: "use `guiport apps` to list")
            }
            return hit
        }
        guard let name, !name.isEmpty else {
            if let t = windowTitle, !t.isEmpty {
                let byTitle = candidates.filter { $0.windowTitles.contains(where: { $0.lowercased().contains(t.lowercased()) }) }
                guard let hit = prefer(byTitle, windowTitle: t) else {
                    throw GuiportError(code: "app_not_found", message: "no running app with a window titled \"\(t)\"", hint: "use `guiport apps` to list")
                }
                return hit
            }
            throw GuiportError(code: "app_not_found", message: "no app specified", hint: "pass --app (or --window)")
        }
        guard let hit = prefer(matches(candidates, name: name, bundleId: \.bundleId, appName: \.name), windowTitle: windowTitle) else {
            throw GuiportError(code: "app_not_found", message: "no running app matches \"\(name)\"", hint: "use `guiport apps` to list")
        }
        return hit
    }

    /// Every candidate in the best matching tier: exact bundle id, then exact
    /// name, then name substring, then bundle id substring. A window never
    /// lets a looser match ("Sticky Notes") beat an exact one ("Notes").
    public static func matches<T>(_ items: [T], name: String, bundleId: @escaping (T) -> String?, appName: @escaping (T) -> String?) -> [T] {
        let lc = name.lowercased()
        let tiers: [(T) -> Bool] = [
            { bundleId($0)?.lowercased() == lc },
            { appName($0)?.lowercased() == lc },
            { appName($0)?.lowercased().contains(lc) ?? false },
            { bundleId($0)?.lowercased().contains(lc) ?? false },
        ]
        for tier in tiers {
            let found = items.filter(tier)
            if !found.isEmpty { return found }
        }
        return []
    }

    private static func prefer(_ matches: [AppCandidate], windowTitle: String?) -> AppCandidate? {
        guard !matches.isEmpty else { return nil }
        if let t = windowTitle, !t.isEmpty {
            let titled = matches.filter { $0.windowTitles.contains(where: { $0.lowercased().contains(t.lowercased()) }) }
            if !titled.isEmpty { return titled.sorted { $0.windowCount > $1.windowCount }.first }
        }
        return matches.sorted { $0.windowCount > $1.windowCount }.first
    }
}
