import XCTest
import GuiportCore

final class RFBHandshakeTests: XCTestCase {
    private func serverInit(width: UInt16 = 800, height: UInt16 = 600, name: String = "test") -> [UInt8] {
        var data: [UInt8] = [UInt8(width >> 8), UInt8(width & 0xFF), UInt8(height >> 8), UInt8(height & 0xFF)]
        data += [UInt8](repeating: 0, count: 16)
        let nameBytes = [UInt8](name.utf8)
        data += [UInt8(nameBytes.count >> 24), UInt8((nameBytes.count >> 16) & 0xFF), UInt8((nameBytes.count >> 8) & 0xFF), UInt8(nameBytes.count & 0xFF)]
        data += nameBytes
        return data
    }

    func testServerVersion() throws {
        XCTAssertEqual(try RFBHandshake.parseServerVersion([UInt8]("RFB 003.889\n".utf8)), "RFB 003.889\n")
        XCTAssertThrowsError(try RFBHandshake.parseServerVersion([UInt8]("RFB 003.889".utf8)))
        XCTAssertThrowsError(try RFBHandshake.parseServerVersion([UInt8]("XXX 003.889\n".utf8)))
        XCTAssertThrowsError(try RFBHandshake.parseServerVersion([]))
    }

    func testSecurityTypes() throws {
        XCTAssertEqual(try RFBHandshake.parseSecurityTypes([4, 30, 33, 36, 35]), [30, 33, 36, 35])
        XCTAssertThrowsError(try RFBHandshake.parseSecurityTypes([0]))
        XCTAssertThrowsError(try RFBHandshake.parseSecurityTypes([3, 30]))
        XCTAssertThrowsError(try RFBHandshake.parseSecurityTypes([1]))
    }

    func testType30Parameters() throws {
        var data: [UInt8] = [0, 2, 0, 128]
        data += [UInt8](repeating: 0xFF, count: 256)
        let parsed = try RFBHandshake.parseType30Parameters(data)
        XCTAssertEqual(parsed.generator, [0, 2])
        XCTAssertEqual(parsed.modulus.count, 128)
        let distinct = try RFBHandshake.parseType30Parameters([0, 2, 0, 64] + [UInt8](repeating: 7, count: 64) + [UInt8](repeating: 9, count: 64))
        XCTAssertEqual(distinct.serverPublicKey, [UInt8](repeating: 9, count: 64))
        let one = [UInt8](repeating: 0, count: 63) + [1]
        XCTAssertThrowsError(try RFBHandshake.parseType30Parameters([0, 2, 0, 64] + [UInt8](repeating: 7, count: 64) + one))
        // Too short, and key lengths outside 64...512 are rejected before reading more.
        XCTAssertThrowsError(try RFBHandshake.parseType30Parameters([0, 2, 0]))
        XCTAssertThrowsError(try RFBHandshake.parseType30Parameters([0, 2, 0, 63] + [UInt8](repeating: 1, count: 126)))
        XCTAssertThrowsError(try RFBHandshake.parseType30Parameters([0, 2, 2, 1] + [UInt8](repeating: 1, count: 1026)))
        XCTAssertThrowsError(try RFBHandshake.parseType30Parameters([0, 2, 0, 64] + [UInt8](repeating: 0, count: 128)))
    }

    func testCredentialField() throws {
        let field = try RFBHandshake.credentialField("ed", randomPadding: { [UInt8](repeating: 0xAB, count: $0) })
        XCTAssertEqual(field.count, 64)
        XCTAssertEqual(Array(field.prefix(3)), [0x65, 0x64, 0])
        XCTAssertTrue(field.suffix(61).allSatisfy { $0 == 0xAB })
        XCTAssertThrowsError(try RFBHandshake.credentialField(String(repeating: "x", count: 64), randomPadding: { _ in [] }))
        XCTAssertNoThrow(try RFBHandshake.credentialField(String(repeating: "x", count: 63), randomPadding: { _ in [] }))
        // A padding source that returns the wrong count must not slip through.
        XCTAssertThrowsError(try RFBHandshake.credentialField("ed", randomPadding: { _ in [] }))
    }

    func testSecurityResult() throws {
        XCTAssertEqual(try RFBHandshake.parseSecurityResult([0, 0, 0, 0]), 0)
        XCTAssertEqual(try RFBHandshake.parseSecurityResult([0, 0, 0, 1]), 1)
        XCTAssertThrowsError(try RFBHandshake.parseSecurityResult([0, 0, 0]))
    }

    func testServerInit() throws {
        let parsed = try RFBHandshake.parseServerInit(serverInit())
        XCTAssertEqual(parsed.width, 800)
        XCTAssertEqual(parsed.height, 600)
        XCTAssertEqual(parsed.name, "test")
        XCTAssertThrowsError(try RFBHandshake.parseServerInit(Array(serverInit().dropLast())))
        XCTAssertThrowsError(try RFBHandshake.parseServerInit([UInt8](repeating: 0, count: 10)))
        var badLength = serverInit()
        badLength[20] = 0xFF; badLength[21] = 0xFF; badLength[22] = 0xFF; badLength[23] = 0xFF
        XCTAssertThrowsError(try RFBHandshake.parseServerInit(badLength))
    }

    func testClientMessages() {
        XCTAssertEqual(RFBHandshake.encodeClientInit(shared: true), [1])
        XCTAssertEqual(RFBHandshake.encodeClientInit(shared: false), [0])
        XCTAssertEqual(RFBHandshake.encodeSetEncodings([0]), [2, 0, 0, 1, 0, 0, 0, 0])
        XCTAssertEqual(RFBHandshake.encodeSetEncodings([-1]), [2, 0, 0, 1, 0xFF, 0xFF, 0xFF, 0xFF])
        XCTAssertEqual(RFBHandshake.encodeFramebufferUpdateRequest(x: 0, y: 0, width: 16, height: 16, incremental: false),
                       [3, 0, 0, 0, 0, 0, 0, 16, 0, 16])
        XCTAssertEqual(RFBHandshake.encodeKeyEvent(down: true, key: 0xFF0D), [4, 1, 0, 0, 0x00, 0x00, 0xFF, 0x0D])
        XCTAssertEqual(RFBHandshake.encodeKeyEvent(down: false, key: 0x61), [4, 0, 0, 0, 0, 0, 0, 0x61])
    }

    func testKeyPlanShiftHandling() throws {
        let plan = try RFBHandshake.keyPlan(for: "aA! /")
        XCTAssertEqual(plan.characters.count, 5)
        XCTAssertEqual(plan.characters[0], [
            .init(key: 0x61, down: true, delayAfter: 0.02),
            .init(key: 0x61, down: false, delayAfter: 0.03),
        ])
        XCTAssertEqual(plan.characters[1].first?.key, 0xFFE1)
        XCTAssertEqual(plan.characters[1].last?.key, 0xFFE1)
        XCTAssertEqual(plan.characters[1].count, 4)
        XCTAssertEqual(plan.characters[2].count, 4, "'!' needs Shift")
        XCTAssertEqual(plan.characters[3].count, 2, "space needs no Shift")
        XCTAssertEqual(plan.characters[4].count, 2, "'/' needs no Shift on a US layout")
        XCTAssertEqual(plan.returnKey, [
            .init(key: 0xFF0D, down: true, delayAfter: 0.02),
            .init(key: 0xFF0D, down: false, delayAfter: 0.03),
        ])
    }

    func testKeyPlanRejectsUnsupportedCharacters() {
        for password in ["päss", "tab\t", "café", "\u{1F600}"] {
            XCTAssertThrowsError(try RFBHandshake.keyPlan(for: password), "rejects \(password)")
            XCTAssertEqual((try? RFBHandshake.keyPlan(for: password)) == nil, true)
        }
        XCTAssertNoThrow(try RFBHandshake.keyPlan(for: ""))
    }
}
