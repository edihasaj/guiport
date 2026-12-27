import Foundation

/// Pure parsing and encoding for the RFB (Screen Sharing) handshake.
/// No I/O: the client reads exact byte counts and hands slices here.
/// Malformed or truncated input always throws; nothing traps.
public enum RFBHandshake {
    public static let clientVersion = "RFB 003.889\n"
    public static let signInSecurityType: UInt32 = 30
    public static let credentialFieldLength = 64
    /// A credential is at most 63 bytes plus its NUL terminator.
    public static let maxCredentialBytes = credentialFieldLength - 1
    public static let maxKeyLength = 512
    public static let maxNameLength = 4096
    public static let rawEncoding: Int32 = 0
    public static let shiftKey: UInt32 = 0xFFE1
    public static let returnKey: UInt32 = 0xFF0D
    public static let backspaceKey: UInt32 = 0xFF08

    // MARK: - Server version

    public static func parseServerVersion(_ data: [UInt8]) throws -> String {
        guard data.count == 12, data.starts(with: [UInt8]("RFB ".utf8)), data.last == 0x0A else {
            throw UnlockError.protocolFailure("unexpected server version")
        }
        guard let version = String(bytes: data, encoding: .utf8) else {
            throw UnlockError.protocolFailure("unexpected server version")
        }
        return version
    }

    // MARK: - Security types

    public static func parseSecurityTypes(_ data: [UInt8]) throws -> [UInt32] {
        guard let count = data.first, count > 0, data.count == Int(count) + 1 else {
            throw UnlockError.protocolFailure("invalid security type list")
        }
        return data.dropFirst().map { UInt32($0) }
    }

    public static func encodeSecurityType(_ type: UInt32) -> [UInt8] { [UInt8(type & 0xFF)] }

    // MARK: - Security type 30 parameters

    public struct Type30Parameters: Equatable, Sendable {
        public let generator: [UInt8]
        public let modulus: [UInt8]
        public let serverPublicKey: [UInt8]
    }

    public static func parseType30Parameters(_ data: [UInt8]) throws -> Type30Parameters {
        guard data.count >= 4 else { throw UnlockError.protocolFailure("truncated type 30 parameters") }
        let keyLength = Int(data[2]) << 8 | Int(data[3])
        guard (64...maxKeyLength).contains(keyLength), data.count == 4 + 2 * keyLength else {
            throw UnlockError.protocolFailure("invalid type 30 key length")
        }
        let generator = Array(data[0..<2])
        guard generator != [0, 0] else { throw UnlockError.protocolFailure("invalid type 30 generator") }
        let modulus = Array(data[4..<(4 + keyLength)])
        guard modulus.contains(where: { $0 != 0 }) else {
            throw UnlockError.protocolFailure("invalid type 30 modulus")
        }
        let serverPublicKey = Array(data[(4 + keyLength)...])
        // 0 and 1 would make the shared key known to everyone.
        guard serverPublicKey.dropLast().contains(where: { $0 != 0 }) || serverPublicKey[keyLength - 1] > 1 else {
            throw UnlockError.protocolFailure("invalid type 30 public key")
        }
        return Type30Parameters(generator: generator, modulus: modulus, serverPublicKey: serverPublicKey)
    }

    // MARK: - Credential fields

    /// One 64-byte field: the value, a NUL, then random padding. The caller
    /// supplies the padding bytes so this stays pure and testable.
    public static func credentialField(_ value: String, randomPadding: (Int) throws -> [UInt8]) throws -> [UInt8] {
        let bytes = [UInt8](value.utf8)
        guard bytes.count <= maxCredentialBytes else {
            throw UnlockError.protocolFailure("credential too long")
        }
        var field = bytes + [0]
        field.append(contentsOf: try randomPadding(credentialFieldLength - field.count))
        guard field.count == credentialFieldLength else {
            throw UnlockError.protocolFailure("random padding failed")
        }
        return field
    }

    // MARK: - Security result

    public static func parseSecurityResult(_ data: [UInt8]) throws -> UInt32 {
        guard data.count == 4 else { throw UnlockError.protocolFailure("truncated security result") }
        return (UInt32(data[0]) << 24) | (UInt32(data[1]) << 16) | (UInt32(data[2]) << 8) | UInt32(data[3])
    }

    // MARK: - ServerInit

    public struct ServerInit: Equatable, Sendable {
        public let width: UInt16
        public let height: UInt16
        public let name: String
        public init(width: UInt16, height: UInt16, name: String) {
            self.width = width; self.height = height; self.name = name
        }
    }

    public static func parseServerInit(_ data: [UInt8]) throws -> ServerInit {
        guard data.count >= 24 else { throw UnlockError.protocolFailure("truncated ServerInit") }
        let width = UInt16(data[0]) << 8 | UInt16(data[1])
        let height = UInt16(data[2]) << 8 | UInt16(data[3])
        let nameLength = Int((UInt32(data[20]) << 24) | (UInt32(data[21]) << 16) | (UInt32(data[22]) << 8) | UInt32(data[23]))
        // Check the declared length before trusting it for allocation.
        guard nameLength <= maxNameLength, data.count == 24 + nameLength, width > 0, height > 0 else {
            throw UnlockError.protocolFailure("invalid ServerInit")
        }
        return ServerInit(width: width, height: height, name: String(decoding: data[24...], as: UTF8.self))
    }

    // MARK: - Client messages

    public static func encodeClientInit(shared: Bool) -> [UInt8] { [shared ? 1 : 0] }

    public static func encodeSetEncodings(_ encodings: [Int32]) -> [UInt8] {
        var out: [UInt8] = [2, 0] + bigEndian(UInt16(encodings.count))
        for encoding in encodings { out += bigEndian(UInt32(bitPattern: encoding)) }
        return out
    }

    public static func encodeFramebufferUpdateRequest(x: UInt16, y: UInt16, width: UInt16, height: UInt16, incremental: Bool) -> [UInt8] {
        [3, incremental ? 1 : 0] + bigEndian(x) + bigEndian(y) + bigEndian(width) + bigEndian(height)
    }

    public static func encodeKeyEvent(down: Bool, key: UInt32) -> [UInt8] {
        [4, down ? 1 : 0, 0, 0] + bigEndian(key)
    }

    // MARK: - Key plan

    public struct KeyStep: Equatable, Sendable {
        public let key: UInt32
        public let down: Bool
        /// Wait after sending this step; mirrors the proven reference timings.
        public let delayAfter: TimeInterval
        public init(key: UInt32, down: Bool, delayAfter: TimeInterval) {
            self.key = key; self.down = down; self.delayAfter = delayAfter
        }
    }

    public struct KeyPlan: Equatable, Sendable {
        /// One entry per password character, then the Return press.
        public let characters: [[KeyStep]]
        public let returnKey: [KeyStep]
        public init(characters: [[KeyStep]], returnKey: [KeyStep]) {
            self.characters = characters; self.returnKey = returnKey
        }
    }

    private static let shiftedCharacters = Set("~!@#$%^&*()_+{}|:\"<>?ABCDEFGHIJKLMNOPQRSTUVWXYZ".unicodeScalars.map { Character($0) })

    /// Turns a password into key presses. Only printable ASCII 32...126 can
    /// be typed this way; anything else is refused before any key is sent.
    public static func keyPlan(for password: String) throws -> KeyPlan {
        var characters: [[KeyStep]] = []
        for character in password {
            guard let scalar = character.unicodeScalars.first,
                  character.unicodeScalars.count == 1,
                  (32...126).contains(scalar.value) else {
                throw UnlockError.unsupportedPassword
            }
            let key = UInt32(scalar.value)
            let tap: [KeyStep] = [
                KeyStep(key: key, down: true, delayAfter: 0.02),
                KeyStep(key: key, down: false, delayAfter: 0.03),
            ]
            if shiftedCharacters.contains(character) {
                characters.append([
                    KeyStep(key: shiftKey, down: true, delayAfter: 0.02),
                ] + tap + [
                    KeyStep(key: shiftKey, down: false, delayAfter: 0.02),
                ])
            } else {
                characters.append(tap)
            }
        }
        return KeyPlan(
            characters: characters,
            returnKey: [
                KeyStep(key: returnKey, down: true, delayAfter: 0.02),
                KeyStep(key: returnKey, down: false, delayAfter: 0.03),
            ]
        )
    }
}

private func bigEndian(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 0xFF)] }
private func bigEndian(_ value: UInt32) -> [UInt8] {
    [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
}
