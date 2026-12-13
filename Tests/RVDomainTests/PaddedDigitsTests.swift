import Foundation
import Testing
import RVDomain

// paddedDigits replaces String(format:) for integers in strict-memory-safety
// modules; it must write exactly what printf did.
@Suite("paddedDigits matches printf")
struct PaddedDigitsTests {
    @Test func decimalMatchesPrintf() {
        for value in [-1_000, -61, -9, -1, 0, 1, 5, 9, 10, 59, 99, 100, 3_599, Int.max, Int.min + 1] {
            for width in [0, 1, 2, 3, 4] {
                #expect(value.paddedDigits(width: width) == String(format: "%0\(width)ld", value), "\(value) w\(width)")
            }
        }
    }

    @Test func hexMatchesPrintf() {
        let values: [UInt32] = [0, 1, 0x0A, 0x1F, 0x7F, 0xFF, 0x2028, 0xFFFF, 0x1_0000, 0x10_FFFF]
        for value in values {
            #expect(value.paddedDigits(width: 4, radix: 16) == String(format: "%04x", value))
            #expect(value.paddedDigits(width: 4, radix: 16, uppercase: true) == String(format: "%04X", value))
        }
        for byte in UInt8.min...UInt8.max {
            #expect(byte.paddedDigits(width: 2, radix: 16) == String(format: "%02x", byte))
            #expect(byte.paddedDigits(width: 2, radix: 16, uppercase: true) == String(format: "%02X", byte))
        }
        for unit: UInt16 in [0, 0x1B, 0xD83D, 0xDE00, 0xFFFF] {
            #expect(unit.paddedDigits(width: 4, radix: 16) == String(format: "%04x", unit))
        }
    }

    @Test func cFormattedDoubleMatchesStringFormat() {
        for value in [0.0, 0.004, 0.125, 1.5, 12.345, 99.99, 1234.5678, -2.25] {
            #expect(value.formatted(c: "%.1f") == String(format: "%.1f", value))
            #expect(value.formatted(c: "%.2f") == String(format: "%.2f", value))
            #expect(value.formatted(c: "%.3g") == String(format: "%.3g", value))
        }
    }
}
