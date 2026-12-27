import Foundation

/// `base ^ exponent mod modulus` on big-endian bytes, for the Screen Sharing
/// sign-in. Returns as many bytes as the modulus has. Montgomery
/// multiplication, so the modulus must be odd, as every large prime is.
public func modPow(_ base: [UInt8], _ exponent: [UInt8], _ modulus: [UInt8]) throws -> [UInt8] {
    guard let last = modulus.last, last & 1 == 1 else { throw UnlockError.protocolFailure("invalid modulus") }
    let field = Montgomery(modulus: limbs(modulus))
    let bits: [Bool] = exponent.flatMap { byte in (0..<8).reversed().map { (byte >> $0) & 1 == 1 } }
    let factor = field.multiply(field.reduce(base), field.rSquared)
    var result = field.multiply(field.reduce([1]), field.rSquared)
    for bit in bits.drop(while: { !$0 }) {
        result = field.multiply(result, result)
        if bit { result = field.multiply(result, factor) }
    }
    let plain = field.multiply(result, [1] + [UInt32](repeating: 0, count: field.count - 1))
    let littleEndian = plain.flatMap { limb in (0..<4).map { UInt8(truncatingIfNeeded: limb >> (8 * $0)) } }
    return littleEndian.prefix(modulus.count).reversed()
}

/// Little-endian 32-bit limbs from big-endian bytes.
private func limbs(_ bytes: [UInt8]) -> [UInt32] {
    var out = [UInt32](repeating: 0, count: (bytes.count + 3) / 4)
    for (index, byte) in bytes.reversed().enumerated() { out[index / 4] |= UInt32(byte) << (8 * (index % 4)) }
    return out
}

private struct Montgomery {
    let modulus: [UInt32]
    let count: Int
    /// -1 / modulus mod 2^32.
    let inverse: UInt32
    /// (2^(32 * count))^2 mod modulus.
    private(set) var rSquared: [UInt32] = []

    init(modulus: [UInt32]) {
        self.modulus = modulus
        count = modulus.count
        var guess: UInt32 = 1
        for _ in 0..<5 { guess = guess &* (2 &- modulus[0] &* guess) }  // Newton: right bits double each time.
        inverse = 0 &- guess
        rSquared = reduce([1])
        for _ in 0..<(64 * count) { double(&rSquared) }
    }

    /// Big-endian bytes of any length, mod the modulus.
    func reduce(_ bytes: [UInt8]) -> [UInt32] {
        var value = [UInt32](repeating: 0, count: count)
        for byte in bytes {
            for shift in (0..<8).reversed() { double(&value, adding: UInt32((byte >> shift) & 1)) }
        }
        return value
    }

    private func double(_ value: inout [UInt32], adding bit: UInt32 = 0) {
        var carry = bit
        for index in 0..<count {
            let next = value[index] >> 31
            value[index] = (value[index] << 1) | carry
            carry = next
        }
        subtractIfNeeded(&value, overflow: carry)
    }

    /// `value` plus the overflow limb is below twice the modulus.
    private func subtractIfNeeded(_ value: inout [UInt32], overflow: UInt32) {
        var difference = value, borrow: UInt32 = 0
        for index in 0..<count {
            let (first, under) = value[index].subtractingReportingOverflow(modulus[index])
            let (second, underAgain) = first.subtractingReportingOverflow(borrow)
            difference[index] = second
            borrow = under || underAgain ? 1 : 0
        }
        if overflow >= borrow { value = difference }
    }

    /// lhs * rhs / 2^(32 * count) mod modulus.
    func multiply(_ lhs: [UInt32], _ rhs: [UInt32]) -> [UInt32] {
        var total = [UInt32](repeating: 0, count: count + 2)
        for limb in lhs {
            var carry: UInt64 = 0
            for index in 0..<count {
                carry += UInt64(total[index]) + UInt64(limb) * UInt64(rhs[index])
                total[index] = UInt32(truncatingIfNeeded: carry)
                carry >>= 32
            }
            carry += UInt64(total[count])
            total[count] = UInt32(truncatingIfNeeded: carry)
            total[count + 1] = UInt32(carry >> 32)

            let factor = total[0] &* inverse
            carry = (UInt64(total[0]) + UInt64(factor) * UInt64(modulus[0])) >> 32
            for index in 1..<max(count, 1) {
                carry += UInt64(total[index]) + UInt64(factor) * UInt64(modulus[index])
                total[index - 1] = UInt32(truncatingIfNeeded: carry)
                carry >>= 32
            }
            carry += UInt64(total[count])
            total[count - 1] = UInt32(truncatingIfNeeded: carry)
            total[count] = total[count + 1] + UInt32(carry >> 32)
        }
        var result = Array(total[..<count])
        subtractIfNeeded(&result, overflow: total[count])
        return result
    }
}
