import RVPresentation
import RVTheme
import Testing
@testable import RVCLI

struct HelpSearchTests {
    @Test func aJobFindsItsCommand() {
        #expect(HelpSearch.find("stop terraform destroy").first?.command == "rv protect terraform")
        #expect(HelpSearch.find("add a key").first?.command == "rv keys add")
        #expect(HelpSearch.find("rewind the last turn").first?.command == "rv undo")
        #expect(HelpSearch.find("add a key").count == 1)
        // One answer, not every job that shares a word.
        #expect(HelpSearch.find("undo a delete").map(\.command) == ["rv undo"])
        #expect(HelpSearch.text("undo a delete", palette: colorOffPalette).hasPrefix("> Take back the agent's last turn, or a delete: rv undo\n"))
        // A found job is a next step, not something done.
        #expect(HelpSearch.text("undo a delete", palette: colorOffPalette).contains("✓") == false)
    }

    @Test func nothingFoundPointsAtEveryCommand() {
        #expect(HelpSearch.text("make coffee", palette: colorOffPalette)
            == "✕ Nothing in rv does that yet.\n\n  Every command:\n    rv help all\n")
    }

    @Test func onlyAQuotedJobIsASearch() {
        #expect(HelpSearch.query(arguments: ["help", "add a key"]) == "add a key")
        #expect(HelpSearch.query(arguments: ["help", "keys"]) == nil)
        #expect(HelpSearch.query(arguments: ["help", "keys", "--help"]) == nil)
        #expect(HelpSearch.query(arguments: ["keys", "add a key"]) == nil)
    }
}

/// rv help, round two: each front-door word's page is short; --all is the
/// full page.
struct HelpShortTests {
    @Test func keysPageIsShortAndPointsAtEveryOption() {
        let text = HelpDispatch.text(.keys, palette: colorOffPalette)
        #expect(text.hasPrefix("◆ rv keys  Keys your agents use but never see\n\nUsage:\n  rv keys [list]\n"))
        #expect(text.contains("[--robot]") == false)
        #expect(text.contains("  Keep the key you just copied") && text.contains("rv keys add\n"))
        #expect(text.hasSuffix("> Every option and note: rv keys --help --all\n"))
        #expect(HelpDispatch.text(.keys, palette: colorOffPalette, all: true).contains("Notes"))
    }

    @Test func allOnlyAfterTheHelpFlag() {
        #expect(HelpDispatch.wantsAll(["keys", "--help", "--all"]))
        #expect(HelpDispatch.wantsAll(["help", "keys", "--all"]))
        #expect(HelpDispatch.wantsAll(["log", "--all", "--help"]) == false)
    }

    @Test func everyFrontWordHasAShortPage() {
        for topic in [HelpTopic.agents, .undo, .keys, .log, .explain, .protect, .mcp, .doctor, .connect, .pause, .try] {
            #expect(HelpShort.spec(topic) != nil, "\(topic)")
        }
    }

    /// Uninstall takes the short page, still with no pasteable teardown:
    /// no jobs, so no examples.
    @Test func uninstallHasAShortPageWithNoJobs() {
        #expect(HelpShort.spec(.uninstall)?.jobs.isEmpty == true)
    }

    @Test func theTopLineSaysWhereYouStand() {
        #expect(HelpStandingProbe.standing(agents: 3) == .covered(agents: 3))
        #expect(HelpStandingProbe.standing(agents: 0) == .notSetUp(start: "rv claude"))
        #expect(HelpStandingProbe.standing(agents: 3, observing: true) == .observing(agents: 3))
        #expect(HelpStandingProbe.standing(agents: 0, observing: true) == .notSetUp(start: "rv claude"))
    }
}
