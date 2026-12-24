import RVDomain
import RVPacks
import Testing
@testable import RVService

/// `DiskRuleClass.table` is the one place that says what observe and the
/// default mode do with a disk rule. It names every rule the pack ships, and
/// no other, so none can be left out without anyone noticing.
@Suite("Disk rule classes")
struct DiskRuleClassTests {
    @Test("every system.disk rule the pack ships has a class, and nothing else does")
    func tableIsThePack() throws {
        let shipped = Set(try PackRegistry.loadDocument(.systemDisk).destructive.map(\.name))
        let classed = Set(DiskRuleClass.table.keys)
        #expect(shipped.count > 50)
        #expect(shipped.subtracting(classed).isEmpty, "class these in DiskRuleClass.table: what does observe do with them?")
        #expect(classed.subtracting(shipped).isEmpty, "no pack ships these")
    }

    @Test("a disk rule with no row stops in every mode; a rule of another pack has no class")
    func unclassedFailsClosed() {
        #expect(DiskRuleClass.of(RuleID(pack: .systemDisk, pattern: "brand-new")) == .catastrophe)
        #expect(DiskRuleClass.of(RuleID(pack: .coreFilesystem, pattern: "mkfs")) == nil)
    }
}
