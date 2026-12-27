#if os(macOS)
import Darwin
import Foundation
import GuiportCore

/// Port 5900 is not reserved for root: with Screen Sharing off, any program
/// could listen there and be handed the password. So before the sign-in, find
/// the process at the other end and accept only Apple's, run by root, from the
/// system folder that macOS protects even from root.
public enum ScreenSharingOwner {
    static let trustedFolder = "/System/Library/CoreServices/RemoteManagement/"

    @Sendable public static func verify(client fd: Int32) throws {
        let owners = try serverProcesses(client: fd)
        guard !owners.isEmpty, owners.allSatisfy(isTrusted) else {
            throw UnlockError.protocolFailure("the program on the Screen Sharing port is not Apple's")
        }
    }

    static func isTrusted(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == 0 else { return false }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        return String(cString: path).hasPrefix(trustedFolder)
    }

    /// Every process that holds the server end of this connection. Only root
    /// sees the processes of other users.
    static func serverProcesses(client fd: Int32) throws -> [pid_t] {
        let local = try port(of: fd, getsockname), remote = try port(of: fd, getpeername)
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return pids.prefix(Int(max(count, 0))).filter { holds(pid: $0, localPort: remote, remotePort: local) }
    }

    private static func port(of fd: Int32, _ query: (Int32, UnsafeMutablePointer<sockaddr>?, UnsafeMutablePointer<socklen_t>?) -> Int32) throws -> UInt16 {
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { query(fd, $0, &length) }
        }
        guard result == 0 else { throw UnlockError.connectionLost }
        return UInt16(bigEndian: address.sin_port)
    }

    private static func holds(pid: pid_t, localPort: UInt16, remotePort: UInt16) -> Bool {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return false }
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &list, Int32(list.count * stride))
        for entry in list.prefix(Int(max(filled, 0)) / stride) where entry.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            let tcp = info.psi.soi_proto.pri_tcp.tcpsi_ini
            // This connection is IPv4 loopback, so its other end is too.
            guard tcp.insi_vflag & UInt8(INI_IPV4) != 0,
                  tcp.insi_laddr.ina_46.i46a_addr4.s_addr == inet_addr("127.0.0.1") else { continue }
            if UInt16(truncatingIfNeeded: tcp.insi_lport).byteSwapped == localPort,
               UInt16(truncatingIfNeeded: tcp.insi_fport).byteSwapped == remotePort { return true }
        }
        return false
    }
}
#endif
