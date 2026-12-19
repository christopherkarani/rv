import Foundation
import RVTheme
import Testing
@testable import RVCLI

/// rv's live region as the v2 box mockup draws it (2mRemSYPnLNsKg8ezDsR95):
/// times and facts in a right column, inline when narrow, nothing wraps.
@Suite("ink live rows")
struct InkLiveRowTests {
    static let ink = Ink(colorOffPalette)

    @Test func theRightColumnSitsAtTheWindowsEdge() {
        let row = InkLiveRow("628 of 1,013 MB", label: "Image", bar: .init(done: 1, total: 2), right: "1.2 MB/s")
        let frame = row.frame(spinner: "⠹", columns: 80, ink: Self.ink)
        #expect(frame.lines == 1)
        #expect(frame.text.count == 79)
        #expect(frame.text.hasPrefix("⠹ Image     " + String(repeating: "━", count: 13) + String(repeating: "─", count: 13) + " 628 of 1,013 MB"))
        #expect(frame.text.hasSuffix("  1.2 MB/s"))
    }

    @Test func aNarrowWindowPutsTheRightColumnInlineAndNeverWraps() {
        let row = InkLiveRow(
            "packing rv-qa-box for its box", label: "Folder", right: "278 of 412 files", under: "a line under it")
        let frame = row.frame(spinner: "⠹", columns: 50, ink: Self.ink)
        #expect(frame.text.hasPrefix("⠹ Folder    packing rv-qa-box for its box\r\n"))
        #expect(frame.text.split(separator: "\r\n").allSatisfy { $0.count <= 49 })
        #expect(frame.text.hasSuffix("\r\n            a line under it"))
        #expect(InkLiveRow("starting the box").frame(spinner: "⠋", columns: 10, ink: Self.ink).text == "⠋ starti…")
    }

    @Test func theBarOnlyShimmersInColour() {
        let bar = InkLiveRow.Bar(done: 50, total: 100)
        #expect(InkLiveRow.barText(bar, width: 4, ink: Self.ink, tick: 1) == "━━──")
        let colour = Ink(BoxInk.palette(isTerminal: true, environment: [:]))
        let lit = InkLiveRow.barText(bar, width: 10, ink: colour, tick: 1)
        #expect(lit.contains(InkMotion.barShimmerInk))
        let still = InkLiveRow.barText(InkLiveRow.Bar(done: 50, total: 100, shimmers: false), width: 10, ink: colour, tick: 1)
        #expect(still.contains(InkMotion.barShimmerInk) == false)
        #expect(InkLiveRow.barText(.init(done: 500, total: 100), width: 4, ink: Self.ink, tick: 0) == "━━━━")
    }

    @Test func aFinishedStepHasItsTimeOnTheRightOrInBracketsWhenNarrow() {
        let landed = InkLanded("Keys", "OPENAI_API_KEY as a stand-in", seconds: 0.12)
        let wide = landed.text(columns: 60 + 20, ink: Self.ink)
        #expect(wide.hasPrefix("✓ Keys      OPENAI_API_KEY as a stand-in "))
        #expect(wide.hasSuffix(" 0.1s"))
        #expect(wide.count == 79)
        #expect(landed.text(columns: 56, ink: Self.ink) == "✓ Keys      OPENAI_API_KEY as a stand-in [0.1s]")
        #expect(InkLanded("Image", "agent image 1.0 GB · downloaded once", seconds: 846).text(columns: 56, ink: Self.ink)
            == "✓ Image     agent image 1.0 GB · downloaded … [14m 06s]")
        #expect(InkLanded("Image", "agent image 1.0 GB · downloaded once", seconds: 846, short: "1.0 GB · downloaded once")
            .text(columns: 56, ink: Self.ink) == "✓ Image     1.0 GB · downloaded once [14m 06s]")
        // A step under a tenth of a second reads 0.1s, never 4ms.
        #expect(InkLanded("Mac", "ready", seconds: 0.004).text(columns: 56, ink: Self.ink) == "✓ Mac       ready [0.1s]")
    }

    @Test func theSceneDrawsLandingRowsAndTheFactUnderThem() {
        let scene = InkLiveScene(
            landing: [InkLanded("Mac", "ready for boxes", seconds: nil)],
            rows: [InkLiveRow("628 of 1,013 MB", label: "Image", under: "layer 10 of 15")],
            footer: "while you wait · rv undo rewinds any turn")
        let frame = scene.frame(tick: 0, columns: 80, ink: Self.ink)
        #expect(frame.lines == 5)
        #expect(frame.text.components(separatedBy: "\r\n") == [
            "✓ Mac       ready for boxes",
            "⠋ Image     628 of 1,013 MB",
            "            layer 10 of 15",
            "",
            "  while you wait · rv undo rewinds any turn",
        ])
        // No rows running: no fact.
        #expect(InkLiveScene(footer: "x").frame(tick: 0, columns: 80, ink: Self.ink).lines == 0)
    }
}

@Suite("rv workspace close says one line")
struct WorkspaceCloseLineTests {
    @Test func closingABoxIsOneDoneLineNeverTheHostsIds() {
        let line = WorkspaceCommandRun.closedLine(
            project: "/Users/me/qa-v2-new", home: "/Users/me", seconds: 0.31, ink: Ink(colorOffPalette))
        #expect(line == "✓ Closed ~/qa-v2-new's box [0.3s]")
    }
}

@Suite("a box failure names the command that was typed")
struct BoxFailureWordsTests {
    @Test func theFixNamesRvPiAndSaysThePiStopped() {
        let refusal = BoxStartFailure.refusal("terminal output closed")
        let before = BoxStartFailure.said(refusal, again: "rv pi", agentStarted: false, agent: "Pi")
        #expect(before.fix == "run rv pi again; if it repeats: rv doctor")
        #expect(before.why == "The box's terminal closed before the agent started.")
        let after = BoxStartFailure.said(refusal, again: "rv pi", agentStarted: true, agent: "Pi")
        #expect(after.why == "Pi's box stopped talking to this window. The box's terminal closed.")
    }
}
