#if os(macOS)
import Darwin
import Foundation
import GuiportCore

/// Lets guiport processes start captures one after another.
///
/// When two processes reached macOS's capture service (`replayd`) in the same
/// millisecond right after an unlock, it dropped both connections and never
/// answered. The lock is only politeness: after `patience` the capture goes
/// ahead, and macOS frees the lock of a process that dies.
final class CaptureTurn {
    static let patience: TimeInterval = 5
    private var fd: Int32

    init(path: String = SessionBridge.guiportDir + "/capture.lock", patience: TimeInterval = CaptureTurn.patience) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        let end = Date().addingTimeInterval(patience)
        while flock(fd, LOCK_EX | LOCK_NB) != 0, Date() < end { usleep(20_000) }
    }

    func end() {
        if fd >= 0 { close(fd) }
        fd = -1
    }

    deinit { end() }

    static func take<T>(_ work: () throws -> T) rethrows -> T {
        let turn = CaptureTurn()
        defer { turn.end() }
        return try work()
    }
}
#endif
