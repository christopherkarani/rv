import Foundation
import RVTheme
import Testing
@testable import RVCLI

@Suite("rv review on | off, as the mockup shows it")
struct ReviewCommandTests {
    @Test func parsesOnOffAndNothing() {
        #expect(ReviewRequest.parse([]) == .success(.show))
        #expect(ReviewRequest.parse(["on"]) == .success(.turn(on: true)))
        #expect(ReviewRequest.parse(["off"]) == .success(.turn(on: false)))
        #expect((try? ReviewRequest.parse(["maybe"]).get()) == nil)
    }

    @Test func turningOnSaysModelPlanAndWhen() {
        let out = InkSink()
        var steps = InkSteps(palette: colorOffPalette, animate: false, clock: CountingInkClock(), write: { out.add($0) })
        let ink = Ink(colorOffPalette)
        steps.step("Turning review on", { true }, end: { _, seconds in ReviewText.turned(on: true, seconds: seconds, ink: ink) })
        for line in ReviewText.after(on: true, ink: ink) { steps.line(line) }
        let lines = out.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines[0].hasPrefix("✓ Review on  Opus 5.5, high · from the next box"))
        #expect(out.text.contains("Uses your Claude plan."))
        #expect(out.text.hasSuffix("\n\n> Turn it off: rv review off\n"))
    }

    @Test func turningOffSaysWhen() {
        let ink = Ink(colorOffPalette)
        #expect(ReviewText.turned(on: false, seconds: 0.1, ink: ink) == .done("Review off  from the next box", detail: Ink.timing(0.1)))
        #expect(ReviewText.after(on: false, ink: ink).isEmpty)
    }

    @Test func statusNamesTheNextWord() {
        let ink = Ink(colorOffPalette)
        #expect(ReviewText.status(on: false, ink: ink) == """
            ◆ rv review · off

            ○ Review off.

            > Have Opus 5.5 review a box's finished code: rv review on

            """)
        #expect(ReviewText.status(on: true, ink: ink) == """
            ◆ rv review · on · Opus 5.5, high · Claude boxes

            ✓ Review on. Opus 5.5 reviews a box's finished code before Claude stops.

            > Turn it off: rv review off

            """)
    }
}
