#if os(macOS)
import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import GuiportCore

/// Signs in to Screen Sharing on this Mac (RFB security type 30), wakes the
/// lock screen and types one password. macOS locks when the connection closes.
public final class ScreenSharingClient: UnlockConnecting {
    private let port: UInt16
    private let verifyServer: (Int32) throws -> Void

    /// `verifyServer` gets the connected socket before anything secret is sent.
    public init(port: UInt16 = 5900, verifyServer: @escaping (Int32) throws -> Void = ScreenSharingOwner.verify) {
        self.port = port; self.verifyServer = verifyServer
    }

    public func connect(user: String, password: String) throws -> UnlockConnection {
        let connection = ScreenSharingConnection(socket: try openSocket())
        do {
            try connection.signIn(user: user, password: password, verifyServer: verifyServer)
            return connection
        } catch {
            connection.close()
            throw error
        }
    }

    private func openSocket() throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnlockError.connectionLost }
        var on: Int32 = 1, timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        // Loopback answers at once: connected, or refused when nobody listens.
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else {
            Darwin.close(fd)
            throw UnlockError.screenSharingOff
        }
        return fd
    }
}

final class ScreenSharingConnection: UnlockConnection {
    private let fd: Int32
    private let lock = NSLock()
    private var alive = true
    private var draining = false
    private var descriptorOpen = true

    init(socket: Int32) { fd = socket }
    deinit { close() }

    var isAlive: Bool { lock.lock(); defer { lock.unlock() }; return alive }

    /// Ends the connection at once. The descriptor itself is released only
    /// when no thread reads it, so its number cannot be reused under a reader.
    func close() {
        lock.lock(); defer { lock.unlock() }
        alive = false
        guard descriptorOpen else { return }
        shutdown(fd, SHUT_RDWR)
        if !draining { Darwin.close(fd); descriptorOpen = false }
    }

    // MARK: - Sign-in

    func signIn(user: String, password: String, verifyServer: (Int32) throws -> Void) throws {
        _ = try RFBHandshake.parseServerVersion(try readExact(12))
        // The server has answered, so it owns the socket and can be identified.
        try verifyServer(fd)
        try send([UInt8](RFBHandshake.clientVersion.utf8))
        let count = try readExact(1)
        let types = try RFBHandshake.parseSecurityTypes(count + readExact(Int(count[0])))
        guard types.contains(RFBHandshake.signInSecurityType) else {
            throw UnlockError.protocolFailure("security type 30 not offered")
        }
        try send(RFBHandshake.encodeSecurityType(RFBHandshake.signInSecurityType))
        try send(try credentials(user: user, password: password, for: readParameters()))
        switch try RFBHandshake.parseSecurityResult(try readExact(4)) {
        case 0: break
        case 1: throw UnlockError.passwordRefused
        default: throw UnlockError.protocolFailure("sign-in not possible now")
        }
        try send(RFBHandshake.encodeClientInit(shared: true))
        let head = try readExact(24)
        let nameLength = head[20..<24].reduce(0) { $0 << 8 | Int($1) }
        guard nameLength <= RFBHandshake.maxNameLength else { throw UnlockError.protocolFailure("invalid ServerInit") }
        _ = try RFBHandshake.parseServerInit(head + readExact(nameLength))
        try send(RFBHandshake.encodeSetEncodings([RFBHandshake.rawEncoding]))
        try send(RFBHandshake.encodeFramebufferUpdateRequest(x: 0, y: 0, width: 16, height: 16, incremental: false))
        startDraining()
    }

    private func readParameters() throws -> RFBHandshake.Type30Parameters {
        let header = try readExact(4)
        let keyLength = Int(header[2]) << 8 | Int(header[3])
        guard keyLength <= RFBHandshake.maxKeyLength else { throw UnlockError.protocolFailure("invalid type 30 key length") }
        return try RFBHandshake.parseType30Parameters(header + readExact(2 * keyLength))
    }

    /// Diffie-Hellman, then both 64-byte fields under AES with the MD5 of the
    /// shared secret. Apple's scheme; it is why this only ever uses loopback.
    private func credentials(user: String, password: String, for parameters: RFBHandshake.Type30Parameters) throws -> [UInt8] {
        let secret = Self.randomBytes(parameters.modulus.count)
        let shared = try modPow(parameters.serverPublicKey, secret, parameters.modulus)
        let publicKey = try modPow(parameters.generator, secret, parameters.modulus)
        let fields = try RFBHandshake.credentialField(user, randomPadding: Self.randomBytes)
            + RFBHandshake.credentialField(password, randomPadding: Self.randomBytes)
        return try Self.encrypt(fields, key: Array(Insecure.MD5.hash(data: shared))) + publicKey
    }

    private static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        arc4random_buf(&bytes, count)
        return bytes
    }

    private static func encrypt(_ plaintext: [UInt8], key: [UInt8]) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: plaintext.count), written = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                             key, key.count, nil, plaintext, plaintext.count, &out, out.count, &written)
        guard status == kCCSuccess, written == plaintext.count else { throw UnlockError.protocolFailure("encryption failed") }
        return out
    }

    /// Reads and drops screen updates, and notices when the server leaves.
    private func startDraining() {
        var forever = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &forever, socklen_t(MemoryLayout<timeval>.size))
        lock.lock(); draining = true; lock.unlock()
        Thread.detachNewThread { [weak self, fd] in
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let received = recv(fd, &buffer, buffer.count, 0)
                if received > 0 || (received < 0 && errno == EINTR) { continue }
                break
            }
            // Without an owner, deinit has already shut the socket down.
            guard let self else { Darwin.close(fd); return }
            self.drained()
        }
    }

    private func drained() {
        lock.lock(); defer { lock.unlock() }
        alive = false; draining = false
        if descriptorOpen { Darwin.close(fd); descriptorOpen = false }
    }

    // MARK: - Typing

    /// The pauses are the ones proven on macOS 27.3: the lock screen drops
    /// keys that arrive right after sign-in or before it has woken up.
    func wake() throws {
        Thread.sleep(forTimeInterval: 1.5)
        try press([.init(key: RFBHandshake.shiftKey, down: true, delayAfter: 0.02),
                   .init(key: RFBHandshake.shiftKey, down: false, delayAfter: 0.03)]) { true }
        Thread.sleep(forTimeInterval: 1.5)
    }

    func typePasswordAndReturn(_ password: String, isLocked: () -> Bool, isWanted: () -> Bool) throws {
        let plan = try RFBHandshake.keyPlan(for: password)
        for (typed, steps) in (plan.characters + [plan.returnKey]).enumerated() {
            guard isWanted() else {
                for _ in 0..<typed {
                    try press([.init(key: RFBHandshake.backspaceKey, down: true, delayAfter: 0.02),
                               .init(key: RFBHandshake.backspaceKey, down: false, delayAfter: 0.03)], isLocked: isLocked)
                }
                throw UnlockError.cancelled
            }
            try press(steps, isLocked: isLocked)
        }
    }

    /// Asks before every key goes down. Keys already down are always released,
    /// also when Return has just unlocked the Mac.
    private func press(_ steps: [RFBHandshake.KeyStep], isLocked: () -> Bool) throws {
        var held: [UInt32] = []
        for step in steps {
            if step.down, !isLocked() {
                for key in held.reversed() { try send(RFBHandshake.encodeKeyEvent(down: false, key: key)) }
                throw UnlockError.notLocked
            }
            try send(RFBHandshake.encodeKeyEvent(down: step.down, key: step.key))
            if step.down { held.append(step.key) } else { held.removeAll { $0 == step.key } }
            Thread.sleep(forTimeInterval: step.delayAfter)
        }
    }

    // MARK: - Bytes

    private func send(_ bytes: [UInt8]) throws {
        // Held for the whole write, so close() cannot free the descriptor under it.
        lock.lock(); defer { lock.unlock() }
        var sent = 0
        while sent < bytes.count {
            guard alive else { throw UnlockError.connectionLost }
            let result = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + sent, bytes.count - sent, 0) }
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { alive = false; throw UnlockError.connectionLost }
            sent += result
        }
    }

    /// Only used during sign-in, before the draining thread exists.
    private func readExact(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count), filled = 0
        while filled < count {
            let result = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + filled, count - filled, 0) }
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { throw UnlockError.connectionLost }
            filled += result
        }
        return bytes
    }
}
#endif
