import RVTestLaws
import Testing
@testable import RVDomain

/// Every hand-written `<` in RVDomain keeps the strict-total-order laws
/// (`RVTestLaws.strictTotalOrderViolations`), and the law kit itself
/// catches the two ways a `<` goes wrong.
@Suite struct ComparableLawTests {
    /// `<` that ignores a field `==` compares: unequal values tie.
    struct IgnoresAField: Comparable, CustomStringConvertible {
        var key: Int
        var note: String
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.key < rhs.key }
        var description: String { "\(key)/\(note)" }
    }

    /// Rock, paper, scissors: every pair is ordered, but not transitively.
    enum Cyclic: Int, Comparable {
        case rock, paper, scissors
        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.rawValue + 1) % 3 == rhs.rawValue }
    }

    @Test func kitCatchesATieBetweenUnequalValues() {
        let found = strictTotalOrderViolations([IgnoresAField(key: 1, note: "a"), IgnoresAField(key: 1, note: "b")])
        #expect(found == ["trichotomy: 1/a vs 1/b: a<b false, b<a false, a==b false"])
    }

    @Test func kitCatchesACycle() {
        let found = strictTotalOrderViolations([Cyclic.rock, .paper, .scissors])
        #expect(found.contains { $0.hasPrefix("transitive:") })
    }

    @Test func kitPassesALawfulOrder() {
        #expect(strictTotalOrderViolations([3, 1, 2, 2, -7]) == [])
    }

    @Test func egressIPAddress() throws {
        let v4 = [[10, 0, 0, 1], [10, 0, 0, 2], [10, 0, 1, 0], [192, 168, 0, 1], [0, 0, 0, 0], [255, 255, 255, 255]]
            .compactMap { EgressIPAddress(ipv4: $0.map(UInt8.init)) }
        let v6 = [[UInt8](repeating: 0, count: 16), [UInt8](repeating: 0, count: 15) + [1], [0xFD] + [UInt8](repeating: 0, count: 15)]
            .compactMap { EgressIPAddress(ipv6: $0) }
        let samples = v4 + v6
        #expect(samples.count == 9)
        #expect(strictTotalOrderViolations(samples) == [])
    }

    @Test func egressCIDR() throws {
        let texts = ["10.0.0.0/8", "10.0.0.0/16", "10.0.0.1", "10.0.0.0/24", "192.168.0.0/16", "::1", "fd00::/8", "fd00::/16"]
        let samples = try texts.map { try EgressCIDR(parsing: $0) }
        #expect(strictTotalOrderViolations(samples) == [])
    }

    @Test func egressBinaryRule() {
        let samples = ["/usr/bin/git", "/usr/bin/gh", "/usr/local/bin/git", "/bin/sh", "/usr/bin/git2"]
            .compactMap(EgressBinaryRule.init(canonicalPath:))
        #expect(samples.count == 5)
        #expect(strictTotalOrderViolations(samples) == [])
    }

    @Test func dialJudgment() {
        #expect(strictTotalOrderViolations([DialJudgment.publicUnicast, .listablePrivate, .never]) == [])
        #expect(DialJudgment.publicUnicast < .never)
    }
}
