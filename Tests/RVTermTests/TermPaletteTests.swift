import Foundation
import RVHistory
import Testing
@testable import RVTerm

/// ctrl-k, `e` reopen, and Stream's ask bar.
@Suite("rv term palette and reopen")
struct TermPaletteTests {
    static let now = TermRunTests.now
    static let calendar = TermRunTests.calendar

    /// One run, ended five seconds ago, in ~/code/app.
    static func finished() -> TermState {
        var state = TermRunTests.busyRun()
        state.absorb(audit: [TermRunTests.event(-5, .runtimeEnded, "/Users/chris/code/app", decision: .info)],
                     now: now, calendar: calendar)
        return state
    }

    static func type(_ text: String, into state: inout TermState) {
        for character in text { _ = state.press(.character(character), width: 80) }
    }

    @Test func typedKeysMeanTheirCommandOutsideThePalette() {
        var state = TermState(now: Self.now, calendar: Self.calendar)
        _ = state.press(.character("2"), width: 80)
        #expect(state.navigation.current == .stream)
        _ = state.press(.character("f"), width: 80)
        #expect(state.stopsOnly)
        #expect(TermInput.command(for: "e") == .enterAgent)
        #expect(TermInput.command(for: "z") == nil)
        #expect(state.press(.character("q"), width: 80) == false)
    }

    @Test func ctrlKOpensThePaletteAndTypingNarrowsIt() {
        var state = TermState(now: Self.now, calendar: Self.calendar)
        _ = state.press(.palette, width: 80)
        guard case .palette = state.sheet else { Issue.record("palette did not open"); return }
        // j, k and q type into the query; they don't move or quit.
        Self.type("keys", into: &state)
        guard case .palette(let palette) = state.sheet else { Issue.record("palette closed"); return }
        #expect(palette.query == "keys")
        #expect(TermPalette.shown(state, palette).map(\.title) == ["All keys"])
        _ = state.press(.backspace, width: 80)
        guard case .palette(let shorter) = state.sheet else { Issue.record("palette closed"); return }
        #expect(shorter.query == "key")
        _ = state.press(.navigation(.escape), width: 80)
        #expect(state.sheet == nil)
    }

    @Test func enterDoesThePickedActionAsItsKeyWould() {
        var state = TermState(now: Self.now, calendar: Self.calendar)
        _ = state.press(.palette, width: 80)
        Self.type("stream", into: &state)
        _ = state.press(.enter, width: 80)
        #expect(state.sheet == nil)
        #expect(state.navigation.current == .stream)
    }

    @Test func aFinishedRunOffersReopenAndHomeFirst() {
        var state = Self.finished()
        let titles = TermPalette.items(state).map(\.title)
        #expect(titles.prefix(4) == ["Open run cc8a1", "Reopen claude's conversation in ~/code/app",
                                      "Bring ~/code/app home", "Close the box run in ~/code/app"])
        _ = state.press(.palette, width: 80)
        Self.type("reopen", into: &state)
        state.canAnswer = true
        _ = state.press(.enter, width: 80)
        #expect(state.takeEnter() == TermEnterRequest(run: "cc8a1", agent: "claude", project: "/Users/chris/code/app",
                                                      arguments: ["--continue"]))
    }

    @Test func reopenOffTheOwnersTerminalShowsTheCommand() {
        var state = Self.finished()
        _ = state.press(.character("e"), width: 80)
        #expect(state.takeEnter() == nil)
        #expect(state.message?.command == "cd /Users/chris/code/app && rv claude --continue")
    }

    @Test func aRunningAgentIsNotReopenedOverItsOwnTerminal() {
        var state = TermRunTests.busyRun()
        state.canAnswer = true
        _ = state.press(.enterAgent, width: 80)
        #expect(state.takeEnter() == nil)
        #expect(state.message?.text.contains("running in the terminal that started it") == true)
    }

    @Test func eachAgentReopensWithItsOwnWords() {
        #expect(TermEnter.arguments(for: "codex") == ["resume", "--last"])
        #expect(TermEnter.arguments(for: "pi") == ["--continue"])
        #expect(TermEnter.arguments(for: "agy") == nil)
    }

    @Test func thePaletteDrawsAt80x24AndWide() {
        var state = Self.finished()
        _ = state.press(.palette, width: 80)
        for (width, height) in [(80, 24), (132, 34)] {
            let lines = TermRunTests.text(state, width: width, height: height)
            #expect(lines.allSatisfy { $0.count <= width })
            #expect(lines.contains { $0.contains(" everything ") })
            #expect(lines.contains { $0.contains("› ⏎") && $0.contains("Open run cc8a1") })
            #expect(lines.contains { $0.contains("e") && $0.contains("Reopen claude's conversation") })
        }
    }

    @Test func nListsEachAgentForThePickedFolderAndStartsOne() {
        var state = Self.finished()
        state.canAnswer = true
        state.folder = "/Users/chris/elsewhere"
        _ = state.press(.character("n"), width: 80)
        guard case .palette(let palette) = state.sheet else { Issue.record("n did not open the palette"); return }
        let titles = TermPalette.shown(state, palette).map(\.title)
        #expect(titles.prefix(5) == ["New claude in ~/code/app", "New codex in ~/code/app", "New agy in ~/code/app",
                                     "New pi in ~/code/app", "New opencode in ~/code/app"])
        _ = state.press(.down, width: 80)
        _ = state.press(.enter, width: 80)
        #expect(state.sheet == nil)
        #expect(state.takeEnter() == TermEnterRequest(run: "", agent: "codex", project: "/Users/chris/code/app", arguments: []))
    }

    @Test func nWithNoRunStartsInTheFolderRvTermOpenedInAndOffTerminalShowsTheCommand() {
        var state = TermState(now: Self.now, calendar: Self.calendar)
        state.folder = "/Users/chris/code/site"
        _ = state.press(.newAgent("claude"), width: 80)
        #expect(state.takeEnter() == nil)
        #expect(state.message?.command == "cd /Users/chris/code/site && rv claude")
    }

    @Test func onARunPageThePaletteListsOnlyWhatWorksThere() {
        var state = TermRunTests.busyRun()
        #expect(TermPalette.items(state).contains { $0.input == .why })
        _ = state.press(.enter, width: 80)
        #expect(state.openRun == "cc8a1")
        #expect(!TermPalette.items(state).contains { $0.input == .why || $0.input == .boxOnly })
        // On the changes page a picked action leaves the page and happens.
        _ = state.press(.changes, width: 80)
        _ = state.press(.palette, width: 80)
        Self.type("stream every", into: &state)
        _ = state.press(.enter, width: 80)
        #expect(state.changes == nil && state.openRun == nil)
        #expect(state.navigation.current == .stream)
    }

    @Test func questionMarkOnARunPageComesBackToTheRun() {
        var state = TermRunTests.busyRun()
        _ = state.press(.enter, width: 80)
        _ = state.press(.character("?"), width: 80)
        #expect(state.sheet == .keys)
        _ = state.press(.navigation(.escape), width: 80)
        #expect(state.sheet == nil)
        #expect(state.openRun == "cc8a1")
    }
}
