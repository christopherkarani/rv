import Foundation
import RVMicroVMCore
import Testing
@testable import RVFirecracker

@Suite("The guest's memory and processor time")
struct GuestUsageTests {
    private static let answer = """
        MemTotal:        2030104 kB
        MemFree:         1500000 kB
        Cached:           300000 kB
        Inactive(file):   120000 kB
        AnonPages:         80000 kB
        Slab:              40000 kB
        workingset_refault_file 17
        cpu  1000 20 300 99999 500 7 3 11 0 0
        """

    @Test("reads what the holder's log and rest decision need")
    func reads() throws {
        let usage = try #require(GuestUsage.read(Self.answer))
        #expect(usage == BoxGuestUsage(
            anonBytes: 80_000 * 1024, fileBytes: 300_000 * 1024, usageBytes: 530_104 * 1024,
            limitBytes: 2_030_104 * 1024, inactiveFileBytes: 120_000 * 1024, slabBytes: 40_000 * 1024,
            refaultFile: 17, cpuMicros: 13_300_000))
    }

    @Test("an answer that is cut, wrong or out of range is no answer", arguments: [
        "", "cpu  1 2 3", "MemTotal: 5 kB\nMemFree: 9 kB",
        answer.replacing("AnonPages:         80000", with: "AnonPages:         many"),
        answer.replacing("MemFree:         1500000", with: "MemFree:         9500000"),
        answer.replacing("cpu  1000 20", with: "cpu  \(UInt64.max) \(UInt64.max)"),
        answer.replacing("Slab:              40000", with: "Slab: \(UInt64.max)"),
    ])
    func refuses(text: String) { #expect(GuestUsage.read(text) == nil) }

    @Test("this host's own files hold every line it asks for")
    func asksForRealLines() throws {
        let text = try GuestUsage.arguments.suffix(3).map { try String(contentsOfFile: $0, encoding: .utf8) }.joined()
        #expect(GuestUsage.read(text) != nil)
    }
}
