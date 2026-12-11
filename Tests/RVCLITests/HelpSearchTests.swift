import RVTheme
import Testing
@testable import RVCLI

struct HelpSearchTests {
    @Test func aJobFindsItsCommand() {
        #expect(HelpSearch.find("stop terraform destroy").first?.command == "rv protect terraform")
        #expect(HelpSearch.find("add a key").first?.command == "rv keys add")
        #expect(HelpSearch.find("rewind the last turn").first?.command == "rv undo")
        #expect(HelpSearch.find("add a key").count == 1)
    }

    @Test func nothingFoundPointsAtEveryCommand() {
        #expect(HelpSearch.text("make coffee", palette: colorOffPalette)
            == "✕ No command for \"make coffee\" yet.\n\n  Every command:\n    rv help all\n")
    }

    @Test func onlyAQuotedJobIsASearch() {
        #expect(HelpSearch.query(arguments: ["help", "add a key"]) == "add a key")
        #expect(HelpSearch.query(arguments: ["help", "keys"]) == nil)
        #expect(HelpSearch.query(arguments: ["help", "keys", "--help"]) == nil)
        #expect(HelpSearch.query(arguments: ["keys", "add a key"]) == nil)
    }
}
