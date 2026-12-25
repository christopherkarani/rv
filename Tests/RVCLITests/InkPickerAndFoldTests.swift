import Foundation
import RVTheme
import Testing
@testable import RVCLI

/// The bold look's picker, apart from the terminal: keys move, typing
/// filters, Enter picks, Esc leaves.
@Suite struct InkPickerTests {
    static let items = [
        InkPicker.Item(row: "alpha", search: "alpha", preview: ["  first"]),
        InkPicker.Item(row: "beta", search: "beta", preview: []),
        InkPicker.Item(row: "gamma", search: "Gamma ray", preview: ["  third"]),
    ]

    @Test func arrowsMoveAndStopAtTheEnds() {
        var state = InkPicker.State(count: 3)
        #expect(state.apply(.up, items: Self.items) == .keepGoing)
        #expect(state.selected == 0)
        _ = state.apply(.down, items: Self.items)
        #expect(state.selected == 1)
        _ = state.apply(.down, items: Self.items)
        _ = state.apply(.down, items: Self.items)
        #expect(state.selected == 2)
        _ = state.apply(.up, items: Self.items)
        #expect(state.selected == 1)
        #expect(state.apply(.enter, items: Self.items) == .picked(1))
    }

    /// A row wider than the terminal takes two of its rows; erasing one per
    /// line left the top of the old list on screen.
    @Test func erasingCountsWrappedRows() {
        #expect(InkPicker.erase("", columns: 20) == "")
        #expect(InkPicker.erase("one\ntwo\n", columns: 20) == "\r\u{1B}[2A\u{1B}[J")
        #expect(InkPicker.erase(String(repeating: "x", count: 45) + "\ntwo\n", columns: 20) == "\r\u{1B}[4A\u{1B}[J")
    }

    @Test func escapeLeavesWithNothingPicked() {
        var state = InkPicker.State(count: 3)
        _ = state.apply(.down, items: Self.items)
        #expect(state.apply(.cancel, items: Self.items) == .left)
        #expect(state.apply(.other, items: Self.items) == .keepGoing)
        #expect(state.selected == 1)
    }

    @Test func typingFiltersCaseBlindAndMovesToTheFirstMatch() {
        var state = InkPicker.State(count: 3)
        _ = state.apply(.character("R"), items: Self.items)
        #expect(state.filter == "R")
        #expect(state.matches(Self.items) == [2])
        #expect(state.selected == 2)
        #expect(state.apply(.enter, items: Self.items) == .picked(2))
        _ = state.apply(.backspace, items: Self.items)
        #expect(state.filter.isEmpty)
        #expect(state.matches(Self.items) == [0, 1, 2])
        _ = state.apply(.backspace, items: Self.items)
        #expect(state.filter.isEmpty)
    }

    @Test func nothingMatchingPicksNothing() {
        var state = InkPicker.State(count: 3)
        _ = state.apply(.character("z"), items: Self.items)
        #expect(state.matches(Self.items).isEmpty)
        #expect(state.apply(.down, items: Self.items) == .keepGoing)
        #expect(state.apply(.enter, items: Self.items) == .keepGoing)
    }

    @Test func bytesBecomeKeys() {
        #expect(InkPicker.key([27, 91, 65]) == .up)
        #expect(InkPicker.key([27, 79, 65]) == .up)
        #expect(InkPicker.key([16]) == .up)
        #expect(InkPicker.key([27, 91, 66]) == .down)
        #expect(InkPicker.key([27, 79, 66]) == .down)
        #expect(InkPicker.key([14]) == .down)
        #expect(InkPicker.key([13]) == .enter)
        #expect(InkPicker.key([10]) == .enter)
        #expect(InkPicker.key([27]) == .cancel)
        #expect(InkPicker.key([3]) == .cancel)
        #expect(InkPicker.key([4]) == .cancel)
        #expect(InkPicker.key([127]) == .backspace)
        #expect(InkPicker.key([8]) == .backspace)
        #expect(InkPicker.key(Array("a".utf8)) == .character("a"))
        #expect(InkPicker.key(Array("7".utf8)) == .character("7"))
        #expect(InkPicker.key(Array("/".utf8)) == .character("/"))
        #expect(InkPicker.key(Array(" ".utf8)) == .character(" "))
        #expect(InkPicker.key(Array("é".utf8)) == .character("é"))
        #expect(InkPicker.key([27, 91, 67]) == .other)
        #expect(InkPicker.key([1]) == .other)
        #expect(InkPicker.key(Array("ab".utf8)) == .other)
        #expect(InkPicker.key([0xFF]) == .other)
    }

    @Test func renderShowsTheRowsTheFilterAndThePreview() {
        let picker = InkPicker(ink: Ink(colorOffPalette))
        var state = InkPicker.State(count: 3)
        #expect(picker.render(Self.items, state) == ["❯ alpha", "  beta", "  gamma", "", "  first"])
        _ = state.apply(.down, items: Self.items)
        #expect(picker.render(Self.items, state) == ["  alpha", "❯ beta", "  gamma"])
        _ = state.apply(.character("z"), items: Self.items)
        #expect(picker.render(Self.items, state) == ["  nothing matches “z”", "  filter: z"])
    }

    @Test func aPickerNeedsAPersonAtATerminal() {
        #expect(InkPicker.available(environment: ["CLAUDECODE": "1"]) == false)
        #expect(InkPicker.available(environment: ["CI": "true"]) == false)
    }
}

/// Folding step groups (the bold look): with motion the steps fold into one
/// line; without it the steps stay and the summary follows.
@Suite struct InkStepsFoldTests {
    @Test func rowsCountWrappedLinesAndIgnoreEscapes() {
        #expect(InkSteps.rows("", columns: 80) == 0)
        #expect(InkSteps.rows("a\nb\n", columns: 0) == 2)
        #expect(InkSteps.rows("a\n\nb\n", columns: 80) == 3)
        #expect(InkSteps.rows(String(repeating: "x", count: 25) + "\n", columns: 10) == 3)
        #expect(InkSteps.rows(String(repeating: "x", count: 25) + "\n", columns: 0) == 1)
        #expect(InkSteps.rows("\u{1B}[1;32m" + String(repeating: "x", count: 10) + "\u{1B}[0m\n", columns: 10) == 1)
    }

    @Test func withoutMotionTheStepsStayAndTheSummaryFollows() {
        let out = InkSink()
        let clock = CountingInkClock()
        var steps = InkSteps(palette: colorOffPalette, animate: false, clock: clock, write: { out.add($0) })
        // Powers a terminal would have: still nothing but words off motion.
        steps.powers = TerminalPowers(links: true, progress: true, title: true, notify: .osc777)
        steps.beginGroup(steps: 2, title: "rv setup")
        steps.step("Checking", done: "Checked") {}
        steps.step("Writing", done: "Wrote hooks") {}
        let seconds = steps.foldGroup("Set up", detail: "Claude · Codex", notify: "done")
        #expect(seconds == 0)
        #expect(out.text == "✓ Checked\n✓ Wrote hooks\n✓ Set up  2 steps\n  Claude · Codex\n")
        #expect(out.text.contains("\u{1B}") == false)
        #expect(clock.slept.isEmpty)
    }

    @Test func aGroupOf100msOrMoreShowsItsTime() {
        let out = InkSink()
        let clock = CountingInkClock()
        var steps = InkSteps(palette: colorOffPalette, animate: false, clock: clock, write: { out.add($0) })
        steps.beginGroup(steps: 1)
        steps.step("Downloading", done: "Downloaded") { clock.advance(1_500_000_000) }
        #expect(steps.foldGroup("Ready") == 1.5)
        #expect(out.text == "✓ Downloaded\n✓ Ready  1 step [1.5s]\n")
    }

    @Test func foldingWithNoGroupIsJustTheSummary() {
        let out = InkSink()
        var steps = InkSteps(palette: colorOffPalette, animate: false, clock: CountingInkClock(), write: { out.add($0) })
        #expect(steps.foldGroup("Ready") == 0)
        #expect(out.text == "✓ Ready\n")
    }

    @Test func withMotionTheStepLinesFoldAway() {
        let out = InkSink()
        let clock = CountingInkClock()
        var steps = InkSteps(palette: colorOffPalette, animate: true, clock: clock, write: { out.add($0) })
        steps.beginGroup(steps: 2)
        steps.step("Checking", done: "Checked") {}
        steps.step("Writing", done: "Wrote hooks") {}
        steps.foldGroup("Set up")
        // Two finished lines go back up and away, then the one summary line.
        #expect(out.text.contains("\r\u{1B}[2A\u{1B}[J"))
        // The counting clock adds up the motion's own pauses: two minimum
        // steps, two pops and two after-done pauses make 1.3 s.
        #expect(out.text.hasSuffix("✓ Set up  2 steps [1.3s]\n"))
        // No terminal powers: no OSC sequences.
        #expect(out.text.contains("\u{1B}]") == false)
    }

    @Test func withMotionAndPowersTheTabBarFollowsTheSteps() {
        let out = InkSink()
        var steps = InkSteps(palette: colorOffPalette, animate: true, clock: CountingInkClock(), write: { out.add($0) })
        steps.powers = TerminalPowers(progress: true, title: true)
        steps.beginGroup(steps: 2, title: "rv setup")
        steps.step("Checking", done: "Checked") {}
        steps.step("Writing", done: "Wrote hooks") {}
        steps.foldGroup("Set up")
        let text = out.text
        #expect(text.contains("\u{1B}]2;rv setup\u{07}"))
        let marks = ["\u{1B}]9;4;1;0\u{07}", "\u{1B}]9;4;1;50\u{07}", "\u{1B}]9;4;1;100\u{07}", "\u{1B}]9;4;0;0\u{07}"]
        let positions = marks.compactMap { text.range(of: $0)?.lowerBound }
        #expect(positions.count == marks.count)
        #expect(positions == positions.sorted())
    }

    @Test func motionIsOffUnderAgentMarkers() {
        #expect(InkMotion.allowed(environment: ["CLAUDECODE": "1"], isTerminal: true) == false)
        #expect(InkMotion.allowed(environment: ["CI": "false"], isTerminal: true))
    }
}
