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
    /// An automatic session ends this long after the last guiport command.
    public static let automaticIdle: TimeInterval = 300
    public let maxMinutes: Int
    /// Lock after this many seconds without a command; `nil`: only at the limit.
    public let idle: TimeInterval?
    public init(maxMinutes: Int = defaultMaxMinutes, idle: TimeInterval? = nil) throws {
        guard (1...Self.maxMaxMinutes).contains(maxMinutes) else {
            throw GuiportError(code: "guard_bad_max_minutes",
                               message: "--max-minutes must be between 1 and \(Self.maxMaxMinutes)",
                               hint: "Use a value between 1 and \(Self.maxMaxMinutes); the default is \(Self.defaultMaxMinutes).")
        }
        self.maxMinutes = maxMinutes
        self.idle = idle
    }
}

/// After a person touched the Mac, agents may not unlock it for a while:
/// otherwise the next command would open it again under their hands.
public enum PersonPresence {
    public static let pause: TimeInterval = 120

    /// Ages in seconds. macOS counts what guiport posts as hardware input too,
    /// so input no newer than guiport's own last event does not count.
    public static func blocksUnlock(sinceTouch: TimeInterval?, sinceHardwareInput: TimeInterval, sinceOwnInput: TimeInterval?) -> Bool {
        if let sinceTouch, sinceTouch < pause { return true }
        guard sinceHardwareInput < pause else { return false }
        guard let sinceOwnInput else { return true }
        // The daemon records its own input once a second.
        return sinceHardwareInput < sinceOwnInput - 2
    }
}

// MARK: - Guard state machine (pure, testable)

public enum GuardState: String, Sendable, Equatable { case idle, guarded, locking }

public enum GuardEffect: Equatable, Sendable {
    case hideShield, stopTap, releasePowerAssertion
    case lockNow(reason: String)
    case stopWatchdogClean
    case reject(code: String, message: String)
}

public enum GuardEvent: Equatable, Sendable {
    case start(GuardConfig)
    case activity
    case tick(now: TimeInterval)
    case foreignInput
    case tapDisabled(reEnabled: Bool)
    case displayUncovered
    case daemonSignal
    case stop(keepUnlocked: Bool)
    case watchdogDied
    case sessionLocked
}

/// Pure fail-closed state machine for `guiport guard`. The daemon owns the
/// side effects (windows, tap, power assertion, real lock); it asks this
/// machine what to do and then performs the returned effects. Every path
/// out of `.guarded` that is not an explicit clean stop locks.
public struct GuardMachine: Equatable, Sendable {
    public private(set) var state: GuardState = .idle
    public private(set) var startedAt: TimeInterval?
    public private(set) var deadline: TimeInterval?
    /// Set for an automatic session.
    public private(set) var idle: TimeInterval?
    private var lastActivity: TimeInterval = 0

    public init() {}

    public mutating func handle(_ event: GuardEvent, now: TimeInterval) -> [GuardEffect] {
        switch event {
        case .start(let cfg):
            // An explicit start takes over a session a command has opened.
            guard state == .idle || (state == .guarded && idle != nil && cfg.idle == nil) else {
                return [.reject(code: "guard_already_active", message: "a guard is already active")]
            }
            state = .guarded
            startedAt = now
            deadline = now + TimeInterval(cfg.maxMinutes * 60)
            idle = cfg.idle
            lastActivity = now
            return []
        case .activity:
            lastActivity = now
            return []
        case .tick:
            guard state == .guarded, let d = deadline else { return [] }
            if now >= d { return lock("max_time") }
            if let idle, now - lastActivity >= idle { return lock("idle") }
            return []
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
        case .sessionLocked:
            // Also when macOS was locked by other means (power button, sleep):
            // the cover must not stay on top of the login screen.
            return state == .idle ? [] : release()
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
        state = .idle; startedAt = nil; deadline = nil; idle = nil
        return [.stopWatchdogClean, .stopTap, .hideShield, .releasePowerAssertion]
    }

    /// True when a screen-needing command must fail fast with `screen_locked`.
    public static func blocksScreenWork(_ state: SessionState) -> Bool { state == .locked }
}

// MARK: - Event classification

public enum GuardEventDecision: Equatable, Sendable {
    case passThrough
    /// Refused without locking: another program, not a person at the Mac.
    case swallow
    case swallowAndLock(reason: String)
}

/// Describes one intercepted event. `sourcePID` is `nil` when the platform
/// did not report a source pid for the event.
public struct GuardEventDescriptor: Equatable, Sendable {
    public let tagged: Bool
    public let sourcePID: Int32?
    /// A pointer move with no button held.
    public let isPointerMove: Bool
    public init(tagged: Bool, sourcePID: Int32?, isPointerMove: Bool = false) {
        self.tagged = tagged; self.sourcePID = sourcePID; self.isPointerMove = isPointerMove
    }
}

/// Only the daemon's own tagged events pass. A tagged event from another pid
/// is a guiport CLI that began posting directly just before the guard started;
/// it is refused, but nobody touched the Mac, so it does not lock. The same
/// goes for a bare pointer move posted by another program: keep-awake helpers
/// nudge the pointer every few seconds. Hardware reports no pid, so touching a
/// real mouse locks, and so does any click, scroll or key from any source.
/// This is deliberately *not* a security boundary against malicious code
/// already running as the user. See SECURITY.md.
public func classifyGuardEvent(_ event: GuardEventDescriptor, ownPID: Int32) -> GuardEventDecision {
    guard event.tagged else {
        if event.isPointerMove, let pid = event.sourcePID, pid != ownPID { return .swallow }
        return .swallowAndLock(reason: "untagged_input")
    }
    if let pid = event.sourcePID, pid != ownPID { return .swallow }
    return .passThrough
}

// MARK: - Unseen key presses

/// While a password field has focus, macOS hides key presses from event taps
/// but still counts them. More presses than guiport posted means a person is
/// typing. Pass counters read in this order: macOS first, guiport second.
/// Both only grow and may wrap around.
public struct UnseenKeyDetector: Sendable {
    /// Quiet time after which posted keys must have been counted by macOS.
    /// Starting over then keeps a lost press from hiding a person's.
    public static let settle: TimeInterval = 1
    /// macOS adds the keys that guiport's own unlock typed to its session count
    /// late: 0.2 seconds after the unlock was measured.
    public static let unlockSettle: TimeInterval = 2
    private let lateUntil: TimeInterval
    private var systemBase: UInt32
    private var postedBase: UInt32
    private var lastPosted: UInt32
    private var lastPostedAt: TimeInterval

    /// `lateUntil`: until then, presses that guiport did not post are late ones
    /// from its own unlock. Use it only for a counter that includes those.
    public init(system: UInt32, posted: UInt32, now: TimeInterval, lateUntil: TimeInterval = -.infinity) {
        self.lateUntil = lateUntil
        systemBase = system; postedBase = posted; lastPosted = posted; lastPostedAt = now
    }

    /// True when a key was pressed that guiport did not post.
    public mutating func check(system: UInt32, posted: UInt32, now: TimeInterval) -> Bool {
        let counted = system &- systemBase, own = posted &- postedBase
        if counted > own {
            guard now < lateUntil else { return true }
            systemBase &+= counted - own
        }
        if posted != lastPosted { lastPosted = posted; lastPostedAt = now }
        if now - lastPostedAt >= Self.settle { systemBase = system; postedBase = posted }
        return false
    }
}

// MARK: - Watchdog decision

/// What the watchdog does after waiting for the daemon. The daemon writes a
/// heartbeat byte every second and `STOP` before it ends the guard. A closed
/// pipe means it died; silence means its main thread hangs, and then nothing
/// refuses input any more. Both lock.
public enum WatchdogAction: Equatable, Sendable { case keepWatching, exitClean, lockNow }

public struct WatchdogProtocol: Sendable {
    public static let stopMessage = "STOP\n"
    public static let heartbeat = "."
    /// Seconds without a heartbeat before the watchdog locks.
    public static let patience: TimeInterval = 5
    private var tail = ""
    public init() {}

    /// `nil` data: nothing arrived in time. Empty data: the pipe closed.
    public mutating func received(_ data: Data?) -> WatchdogAction {
        guard let data else { return .lockNow }
        tail = String((tail + String(decoding: data, as: UTF8.self)).suffix(16))
        if tail.contains(Self.stopMessage) { return .exitClean }
        return data.isEmpty ? .lockNow : .keepWatching
    }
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
        guard let hit = prefer(matches(candidates, name: name, bundleId: { $0.bundleId }, appName: { $0.name }), windowTitle: windowTitle) else {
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
