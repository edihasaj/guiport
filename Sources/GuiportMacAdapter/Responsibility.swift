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

        let arguments = Array(arguments.dropFirst())
        guard let sub = subcommand(of: arguments), screenCaptureCommands.contains(sub),
              let child = start(sub, arguments) else { return }
        // A caller that stops us with a signal (a harness calling terminate(),
        // `kill`, a closed session) only reaches this wrapper. Forward it so the
        // child, which owns the capture session, stops too instead of streaming on.
        disclaimedChild = child
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig) { received in
                disclaimedChild?.signal(received)
            }
        }

        let status: Int32
        do { status = try child.wait() } catch { fail(error) }
        if status & 0x7f == 0 {           // exited normally → forward exit code
            exit((status >> 8) & 0xff)
        }
        exit(1)                            // killed by signal → generic failure
    }

    /// First non-flag token (e.g. `guiport --pretty screenshot`).
    static func subcommand(of arguments: [String]) -> String? { arguments.first { !$0.hasPrefix("-") } }

    /// `nil` when neither the agent nor this process could start it.
    private static func start(_ sub: String, _ arguments: [String]) -> CaptureProcess? {
        // Only a stream records the screen by itself. The other commands leave
        // that to `CaptureHelper`, which goes through the agent on its own.
        if sub == "stream", GuiSession.isNeeded {
            do {
                if let agent = try GuiSession.start(arguments, output: 1, error: 2) { return agent }
            } catch { fail(error) }
            GuiSession.warnAboutMissingAgent()
        }
        guard let ownPath = Bundle.main.executablePath else { return nil }
        let program = sub == "stream"
            ? AppPrograms.forStreams(from: CaptureHelper.recorder(at: ownPath) ?? ownPath) ?? ownPath : ownPath
        // stdio inherited by default (no file actions) → transparent passthrough.
        var pid: pid_t = 0
        return spawnDisclaimed(program, arguments, pid: &pid) == 0 ? .child(pid) : nil
    }

    private static func fail(_ error: Error) -> Never {
        FileHandle.standardError.write(Data("Error: \(error)\n".utf8))
        exit(1)
    }

    /// Whether macOS checks this process's own permissions, not its terminal's.
    static var isDisclaimed: Bool { ProcessInfo.processInfo.environment[marker] != nil }

    /// Starts `program` as its own responsible process. Returns 0 or an error number.
    /// `isolated` children get only the files in `actions`, and no ignored or
    /// blocked signals: the agent ignores the ones that would stop them.
    static func spawnDisclaimed(_ program: String, _ arguments: [String],
                                environment: [String: String] = ProcessInfo.processInfo.environment,
                                actions: UnsafePointer<posix_spawn_file_actions_t?>? = nil, isolated: Bool = false,
                                pid: inout pid_t) -> Int32 {
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { return ENOMEM }
        defer { posix_spawnattr_destroy(&attr) }
        guard responsibility_spawnattrs_setdisclaim(&attr, 1) == 0 else { return EINVAL }
        if isolated {
            var all = sigset_t(), none = sigset_t()
            sigfillset(&all)
            sigemptyset(&none)
            posix_spawnattr_setsigdefault(&attr, &all)
            posix_spawnattr_setsigmask(&attr, &none)
            posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        }

        var argv: [UnsafeMutablePointer<CChar>?] = ([program] + arguments).map { strdup($0) }
        argv.append(nil)
        var environment = environment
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
nonisolated(unsafe) private var disclaimedChild: CaptureProcess?

/// Private libsystem entry point: mark a spawned process as its own responsible
/// process for TCC purposes. Stable since macOS 10.14; declared here because it has
/// no public header.
@_silgen_name("responsibility_spawnattrs_setdisclaim")
private func responsibility_spawnattrs_setdisclaim(
    _ attrs: UnsafeMutablePointer<posix_spawnattr_t?>,
    _ disclaim: Int32
) -> Int32
