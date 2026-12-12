import Foundation
import RVIsolation
import RVTheme
import Testing
@testable import RVCLI

/// `rv opencode`'s receipt in rv ink (mockup D).
@Suite("OpenCode receipt screen")
struct OpenCodeReceiptScreenTests {
    static let plain = OpenCodeReceiptScreen(ink: Ink(Palette(for: ColorCapability(colorsEnabled: false))))

    @Test func theReceiptReadsLikeTheMockup() {
        let receipt = OpenCodeRunReceipt(turns: 5, cost: 0.41, tokens: 38_200, model: "claude-sonnet-4.5")
        #expect(Self.plain.lines(receipt, seconds: 252, stops: 1, asks: 1) == [
            "✓ OpenCode done [4m 12s]",
            "$0.41 · 38.2k tokens · 5 steps · claude-sonnet-4.5",
            "✕ 1 stopped · ◐ 1 asked",
        ])
        #expect(Self.plain.hints() == ["> Undo a step: rv undo", "> See the run: rv log"])
    }

    @Test func withoutTheBoxOnlyTheDoneLine() {
        #expect(Self.plain.lines(nil, seconds: 3.2) == ["✓ OpenCode done [3.2s]"])
        #expect(Self.plain.lines(OpenCodeRunReceipt(turns: 1, cost: 0.001), seconds: 1) == [
            "✓ OpenCode done [1.0s]", "<$0.01 · 1 step",
        ])
    }

    @Test func colourFollowsRvInk() {
        let colour = Palette(for: ColorCapability(colorsEnabled: true))
        let screen = OpenCodeReceiptScreen(ink: Ink(colour))
        let lines = screen.lines(OpenCodeRunReceipt(turns: 2, cost: 0.5), seconds: 10)
        #expect(lines[0].hasPrefix(colour.allow + "✓"))
        #expect(lines[1].hasPrefix(colour.silver))
        #expect(screen.hints()[0].contains(colour.command + "rv undo"))
    }
}
