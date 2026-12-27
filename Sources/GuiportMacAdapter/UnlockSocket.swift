#if os(macOS)
import Darwin
import Foundation
import GuiportCore

/// Line-based Unix socket, used by both ends of the unlock helper.
public final class UnlockSocket: @unchecked Sendable {
    public let fd: Int32
    private var buffer = Data()

    public init(fd: Int32) {
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close(fd) }

    /// Ends both directions now, also for a thread that is reading. The
    /// descriptor itself closes with the last reference, so it cannot be
    /// reused under that thread.
    public func shutDown() { shutdown(fd, SHUT_RDWR) }

    public static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    /// `nil` when the helper is not installed, not running or not for us.
    public static func connect(path: String) -> UnlockSocket? {
        guard var address = address(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { close(fd); return nil }
        return UnlockSocket(fd: fd)
    }

    public var peerUID: uid_t? {
        var uid: uid_t = 0, gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }

    @discardableResult
    public func send(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    public enum Line: Equatable { case line(Data), timeout, closed }

    /// The next line, waiting at most `timeout` seconds. Too much data without
    /// a line break counts as closed.
    public func readLine(timeout: TimeInterval) -> Line {
        let deadline = DispatchTime.now() + timeout
        while true {
            if let end = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<end])
                buffer = Data(buffer[(end + 1)...])
                return .line(line)
            }
            guard buffer.count <= UnlockWire.maxLine else { return .closed }
            let now = DispatchTime.now()
            let left = deadline > now ? Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1e6 : 0
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(left.rounded(.up)))
            if ready < 0, errno == EINTR { continue }
            if ready == 0 { return .timeout }
            var chunk = [UInt8](repeating: 0, count: 1024)
            let count = read(fd, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return .closed }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }

    /// Whether the other end is still there. Does not consume data.
    public var peerIsOpen: Bool {
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return count > 0 || (count < 0 && (errno == EAGAIN || errno == EINTR))
    }
}
#endif
