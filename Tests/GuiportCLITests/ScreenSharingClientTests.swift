#if os(macOS)
import CommonCrypto
import CryptoKit
import Darwin
import GuiportCore
@testable import GuiportMacAdapter
import XCTest

/// A Screen Sharing server with the real sign-in, for one client.
private final class FakeScreenSharing: @unchecked Sendable {
    private static let prime: [UInt8] = stride(from: 0, to: 256, by: 2).map { index in
        let hex = Array("FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF")
        return UInt8(String(hex[index...index + 1]), radix: 16)!
    }
    private let listener: Int32, state = NSLock()
    private var client: Int32 = -1, _keys: [(down: Bool, key: UInt32)] = [], _login: [String] = [], _bytes = 0
    let port: UInt16, ended = DispatchSemaphore(value: 0)
    var types: [UInt8] = [30, 33, 36, 35], result: UInt8 = 0, dropAfterKeys = Int.max

    init() {
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let fd = listener
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(fd, $0, length); _ = listen(fd, 1); _ = getsockname(fd, $0, &length) }
        }
        port = UInt16(bigEndian: address.sin_port)
    }
    deinit { close(listener) }

    var keys: [(down: Bool, key: UInt32)] { state.lock(); defer { state.unlock() }; return _keys }
    var login: [String] { state.lock(); defer { state.unlock() }; return _login }
    /// Bytes the client sent after its version line.
    var bytes: Int { state.lock(); defer { state.unlock() }; return _bytes }
    func start() { Thread.detachNewThread { self.serve(); self.ended.signal() } }

    private func read(_ count: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: count), filled = 0
        while filled < count {
            let got = out.withUnsafeMutableBytes { recv(client, $0.baseAddress! + filled, count - filled, 0) }
            guard got > 0 else { return nil }
            filled += got
        }
        state.lock(); _bytes += count; state.unlock()
        return out
    }
    private func write(_ bytes: [UInt8]) { _ = Darwin.send(client, bytes, bytes.count, 0) }

    private func serve() {
        client = accept(listener, nil, nil)
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        defer { close(client) }
        write([UInt8]("RFB 003.889\n".utf8))
        guard read(12) != nil else { return }
        state.lock(); _bytes = 0; state.unlock()
        write([UInt8(types.count)] + types)
        guard read(1) == [30] else { return }
        let secret = (0..<128).map { _ in UInt8.random(in: 0...255) }
        write([0, 2, 0, 128] + Self.prime + (try! modPow([2], secret, Self.prime)))
        guard let encrypted = read(128), let publicKey = read(128) else { return }
        let key = Array(Insecure.MD5.hash(data: try! modPow(publicKey, secret, Self.prime)))
        var plain = [UInt8](repeating: 0, count: 128), written = 0
        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), key, 16, nil, encrypted, 128, &plain, 128, &written)
        let fields = [plain[..<64], plain[64...]].map { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        state.lock(); _login = fields; state.unlock()
        write([0, 0, 0, result])
        guard result == 0, read(1) == [1] else { return }
        write([3, 32, 2, 88] + [UInt8](repeating: 0, count: 16) + [0, 0, 0, 2, 0xC3, 0x28])  // a name that is not UTF-8
        while let kind = read(1)?.first {
            switch kind {
            case 2: guard let head = read(3), read(4 * Int(head[2])) != nil else { return }
            case 3: guard read(9) != nil else { return }; write([UInt8](repeating: 0, count: 100_000))
            case 4:
                guard let event = read(7) else { return }
                state.lock()
                _keys.append((event[0] == 1, event[3...].reduce(0) { $0 << 8 | UInt32($1) }))
                let count = _keys.count
                state.unlock()
                if count >= dropAfterKeys { return }
            default: XCTFail("unexpected message \(kind)"); return
            }
        }
    }
}

final class ScreenSharingClientTests: XCTestCase {
    private let password = "aB 9!~"
    private func connect(_ server: FakeScreenSharing, verify: @escaping (Int32) throws -> Void = { _ in }) throws -> UnlockConnection {
        server.start()
        return try ScreenSharingClient(port: server.port, verifyServer: verify).connect(user: "tester", password: password)
    }
    private func error(_ body: () throws -> Void) -> UnlockError? {
        do { try body(); return nil } catch { return error as? UnlockError }
    }

    func testSignsInTypesOnceAndCloses() throws {
        let server = FakeScreenSharing(), connection = try connect(server)
        XCTAssertEqual(server.login, ["tester", password])
        try connection.wake()
        try connection.typePasswordAndReturn(password, isLocked: { true }, isWanted: { true })
        XCTAssertTrue(connection.isAlive)
        connection.close(); connection.close()
        XCTAssertFalse(connection.isAlive)
        XCTAssertEqual(server.ended.wait(timeout: .now() + 2), .success, "closing must reach the server")
        XCTAssertEqual(server.keys.filter(\.down).map(\.key),
                       [0xFFE1, 0x61, 0xFFE1, 0x42, 0x20, 0x39, 0xFFE1, 0x21, 0xFFE1, 0x7E, 0xFF0D])
        XCTAssertEqual(server.keys.filter(\.down).count, server.keys.filter { !$0.down }.count, "every key is released")
    }

    func testStopsTypingOnceTheMacIsUnlockedAndReleasesShift() throws {
        let server = FakeScreenSharing(), connection = try connect(server)
        var questions = 0
        XCTAssertEqual(error { try connection.typePasswordAndReturn(password, isLocked: { questions += 1; return questions < 3 }, isWanted: { true }) }, .notLocked)
        connection.close()
        _ = server.ended.wait(timeout: .now() + 2)
        XCTAssertEqual(server.keys.map(\.key), [0x61, 0x61, 0xFFE1, 0xFFE1], "no B, and Shift is up again")
    }

    func testTakesBackWhatItTypedWhenNobodyWaitsAnyMore() throws {
        let server = FakeScreenSharing(), connection = try connect(server)
        var questions = 0
        XCTAssertEqual(error { try connection.typePasswordAndReturn("abcd", isLocked: { true }, isWanted: { questions += 1; return questions < 4 }) }, .cancelled)
        connection.close()
        _ = server.ended.wait(timeout: .now() + 2)
        XCTAssertEqual(server.keys.filter(\.down).map(\.key), [0x61, 0x62, 0x63, 0xFF08, 0xFF08, 0xFF08])
    }

    func testFindsTheProcessAtTheOtherEnd() throws {
        let server = FakeScreenSharing()
        var owners: [pid_t] = []
        let connection = try connect(server) { owners = try ScreenSharingOwner.serverProcesses(client: $0) }
        XCTAssertEqual(owners, [getpid()])
        connection.close()
    }

    func testReturnIsReleasedAlthoughItUnlockedTheMac() throws {
        let server = FakeScreenSharing(), connection = try connect(server)
        var questions = 0
        try connection.typePasswordAndReturn("a", isLocked: { questions += 1; return questions <= 2 }, isWanted: { true })
        connection.close()
        _ = server.ended.wait(timeout: .now() + 2)
        XCTAssertEqual(server.keys.last?.key, 0xFF0D)
        XCTAssertEqual(server.keys.last?.down, false)
    }

    func testOnlyARefusalCountsAsAWrongPassword() {
        let refusing = FakeScreenSharing(), busy = FakeScreenSharing(), other = FakeScreenSharing()
        refusing.result = 1; busy.result = 2; other.types = [33, 36]
        XCTAssertEqual(error { _ = try connect(refusing) }, .passwordRefused)
        XCTAssertEqual(error { _ = try connect(busy) }, .protocolFailure("sign-in not possible now"))
        XCTAssertEqual(error { _ = try connect(other) }, .protocolFailure("security type 30 not offered"))
        XCTAssertEqual(error { _ = try ScreenSharingClient(port: 1).connect(user: "a", password: "b") }, .screenSharingOff)
    }

    func testAForeignProgramOnThePortGetsNothing() {
        let server = FakeScreenSharing()
        XCTAssertEqual(error { _ = try connect(server, verify: ScreenSharingOwner.verify) },
                       .protocolFailure("the program on the Screen Sharing port is not Apple's"))
        _ = server.ended.wait(timeout: .now() + 2)
        XCTAssertEqual(server.bytes, 0)
        XCTAssertEqual(server.login, [])
    }

    func testNoticesWhenTheServerLeaves() throws {
        let server = FakeScreenSharing()
        server.dropAfterKeys = 3
        let connection = try connect(server)
        XCTAssertEqual(error { try connection.typePasswordAndReturn("aaaaaaaa", isLocked: { true }, isWanted: { true }) }, .connectionLost)
        XCTAssertFalse(connection.isAlive)
        connection.close()
    }
}
#endif
