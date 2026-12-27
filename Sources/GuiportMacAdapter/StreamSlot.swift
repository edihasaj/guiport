import Darwin
import Foundation

/// Held by the one process that may keep a live capture connection open. A
/// second stream would take the connection away from the first; it takes
/// single pictures instead. macOS frees the slot of a process that dies.
final class StreamSlot {
    private let fd: Int32

    init?(path: String = SessionBridge.guiportDir + "/stream.lock") {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        // Without a lock file there is nothing to share; stream as usual.
        guard fd >= 0 else { return }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { return nil }
    }

    deinit { if fd >= 0 { close(fd) } }
}
