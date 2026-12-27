import Darwin
import Foundation

/// macOS attributes some TCC services to the *responsible* process rather than the
/// calling one. Accessibility is judged on the calling binary's own code identity
/// (so guiport's own grant counts), but **Screen Recording** is judged on the
/// responsible process — which, for a CLI, is the terminal that spawned it. When
/// that terminal lacks (or is denied) Screen Recording, every child inheriting its
/// responsibility is blocked too — including Apple's own `screencapture`, regardless
/// of the child's own grant.
///
/// The fix is to disclaim responsibility from our parent so guiport becomes its own
/// responsible process. Then macOS evaluates guiport's own (already-granted) identity
/// for Screen Recording, independent of which terminal launched it. We do this by
/// re-executing ourselves once via `posix_spawn` with
/// `responsibility_spawnattrs_setdisclaim`, then forwarding the child's exit status.
public enum Responsibility {

    /// Commands that actually touch Screen Recording. Only these pay the re-exec cost.
    private static let screenCaptureCommands: Set<String> = ["screenshot", "stream", "record", "doctor"]

    private static let marker = "GUIPORT_DISCLAIMED"

    /// Re-exec self as our own responsible process when running a screen-capture
    /// command under a parent (terminal) that owns TCC responsibility. Idempotent:
    /// guarded by an env marker so the re-exec'd child runs in-process. Best-effort —
    /// on any failure we simply continue in-process rather than abort.
    public static func disclaimIfNeeded(arguments: [String]) {
        let env = ProcessInfo.processInfo.environment
        if env[marker] != nil { return }

        // First non-flag token is the subcommand (e.g. `guiport --pretty screenshot`).
        guard let sub = arguments.dropFirst().first(where: { !$0.hasPrefix("-") }),
              screenCaptureCommands.contains(sub) else { return }

        guard let ownPath = Bundle.main.executablePath else { return }
        let exePath = sub == "stream" ? AppPrograms.forStreams(from: ownPath) ?? ownPath : ownPath

        // stdio inherited by default (no file actions) → transparent passthrough.
        var pid: pid_t = 0
        guard spawnDisclaimed(exePath, Array(arguments.dropFirst()), pid: &pid) == 0 else { return }
        // A caller that stops us with a signal (a harness calling terminate(),
        // `kill`, a closed session) only reaches this wrapper. Forward it so the
        // child, which owns the capture session, stops too instead of streaming on.
        disclaimedChild = pid
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig) { received in
                if disclaimedChild > 0 { kill(disclaimedChild, received) }
            }
        }

        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR { continue }

        if status & 0x7f == 0 {           // exited normally → forward exit code
            exit((status >> 8) & 0xff)
        }
        exit(1)                            // killed by signal → generic failure
    }

    /// Whether macOS checks this process's own permissions, not its terminal's.
    static var isDisclaimed: Bool { ProcessInfo.processInfo.environment[marker] != nil }

    /// Starts `program` as its own responsible process. Returns 0 or an error number.
    static func spawnDisclaimed(_ program: String, _ arguments: [String],
                                actions: UnsafePointer<posix_spawn_file_actions_t?>? = nil, pid: inout pid_t) -> Int32 {
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { return ENOMEM }
        defer { posix_spawnattr_destroy(&attr) }
        guard responsibility_spawnattrs_setdisclaim(&attr, 1) == 0 else { return EINVAL }

        var argv: [UnsafeMutablePointer<CChar>?] = ([program] + arguments).map { strdup($0) }
        argv.append(nil)
        var environment = ProcessInfo.processInfo.environment
        environment[marker] = "1"
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer {
            for p in argv where p != nil { free(p) }
            for p in envp where p != nil { free(p) }
        }

        return posix_spawn(&pid, program, actions, &attr, argv, envp)
    }
}

/// Child spawned by `disclaimIfNeeded`; read by the signal forwarder.
nonisolated(unsafe) private var disclaimedChild: pid_t = 0

/// Private libsystem entry point: mark a spawned process as its own responsible
/// process for TCC purposes. Stable since macOS 10.14; declared here because it has
/// no public header.
@_silgen_name("responsibility_spawnattrs_setdisclaim")
private func responsibility_spawnattrs_setdisclaim(
    _ attrs: UnsafeMutablePointer<posix_spawnattr_t?>,
    _ disclaim: Int32
) -> Int32
