import Testing
@testable import RVCLI
import RVIsolation
import RVTheme

/// Skills too large for a box are named once, in one dim line.
@Suite("rv box names the skills that stay on the Mac")
struct BoxSkillsLineTests {
    @Test func oneLineNamesThemAndNothingWhenNone() {
        let plain = colorOffPalette
        func kept(_ name: String, _ users: Int = 0) -> BoxSkillStaging.Kept { .init(name: name, users: users) }
        #expect(BoxSkillsLine.text([], palette: plain) == nil)
        #expect(BoxSkillsLine.text([kept("synced")], palette: plain, host: .mac)
            == "  synced skill stays on your Mac · too large for a box\n")
        #expect(BoxSkillsLine.text([kept("gstack", 57)], palette: plain, host: .mac)
            == "  gstack (and 57 using it) skills stay on your Mac · too large for a box\n")
        #expect(BoxSkillsLine.text(["a", "b", "c", "d", "e"].map { kept($0) }, palette: plain, host: .mac)
            == "  a, b, c and 2 more skills stay on your Mac · too large for a box\n")
        #expect(BoxSkillsLine.text([kept("synced")], palette: plain, host: .linux)
            == "  synced skill stays on your machine · too large for a box\n")
    }
}
