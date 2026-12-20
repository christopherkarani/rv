import RVDomain
import RVPresentation
import RVTheme
import RVTUI
import Testing

/// The glance's rvd row and findings once doctor timed rvd.
struct DoctorGlanceSpeedTests {
    static func model(_ speed: DoctorSpeedView?) -> DoctorViewModel {
        var model = DoctorGlanceRendererTests.healthy
        model.speed = speed
        return model
    }

    @Test func aFastRvdSaysHowFastItAnswers() {
        let speed = DoctorSpeedView(timing: DoctorSpeedTiming(answeredMs: Array(repeating: 9, count: 20), sent: 20))
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(Self.model(speed), palette: colorOffPalette).belowHeader
        #expect(lines[0] == "✓ rv is guarding this Mac")
        #expect(lines.contains("  rvd       running · answers in 9 ms"))
    }

    @Test func aSlowRvdSaysWhatItCostAndWhen() {
        let misses = ["14:40", "14:41", "14:52"].map { DoctorMiss(time: $0, kind: .slow, waitedMs: 8_010) }
        let speed = DoctorSpeedView(
            timing: DoctorSpeedTiming(answeredMs: Array(repeating: 600, count: 20), sent: 20),
            missesToday: misses, recentMiss: true)
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(Self.model(speed), palette: colorOffPalette).belowHeader
        #expect(lines[0] == "✕ rv is running, but 2 things need you")
        #expect(lines.contains("  rvd       slow, 3 agent commands stopped today"))
        #expect(lines.contains("  ✕ rvd is slow"))
        #expect(lines.contains("  ✕ rvd missed 3 agent commands today, so they were stopped"))
        #expect(lines.contains("    last at 14:52"))
    }

    /// 18 Dec: misses from hours ago are one grey line under rvd, not
    /// three red findings.
    @Test func earlierMissesAreOneGreyLineUnderRvd() {
        let misses = (0..<22).map { _ in DoctorMiss(time: "01:18", kind: .slow, waitedMs: 2_500, ran: true) }
            + (0..<8).map { _ in DoctorMiss(time: "01:16", kind: .down, ran: true) }
            + [DoctorMiss(time: "03:05", kind: .unchecked, ran: true)]
        let speed = DoctorSpeedView(
            timing: DoctorSpeedTiming(answeredMs: Array(repeating: 12, count: 20), sent: 20), missesToday: misses)
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(Self.model(speed), palette: colorOffPalette).belowHeader
        #expect(lines.contains("            missed 31 earlier today, last at 03:05"))
        #expect(lines.contains { $0.contains("rvd missed") || $0.contains("too slow") } == false)
        #expect(lines[0] == "✓ rv is guarding this Mac")
    }

    @Test func slowIsRedOnlyWhenColourIsOn() {
        let speed = DoctorSpeedView(timing: DoctorSpeedTiming(answeredMs: [700], sent: 1))
        let palette = Palette(for: ColorCapability(colorsEnabled: true))
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(Self.model(speed), palette: palette).belowHeader
        let ink = Ink(palette)
        #expect(lines.contains("  rvd       " + ink.bad("slow") + ink.detail(", answers in 700 ms, slowest 700 ms")))
    }

    @Test func twoRvdsAreAFinding() {
        let speed = DoctorSpeedView(
            timing: DoctorSpeedTiming(answeredMs: [9], sent: 1),
            instances: DoctorRvdInstances(pids: [412, 977], servingPid: 412))
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(Self.model(speed), palette: colorOffPalette).belowHeader
        #expect(lines.contains("  ✕ Two rvds are running"))
        #expect(lines.contains("    pids 412, 977. Hooks may reach one that isn't answering."))
    }

    @Test func aDownRvdKeepsItsOwnRow() {
        var model = Self.model(DoctorSpeedView(timing: nil))
        model.service.state = .down
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("  rvd       not answering"))
    }
}

extension Array where Element == String {
    /// The glance under its ` rv  doctor` header and the gap after it.
    fileprivate var belowHeader: [String] { Array(dropFirst(2)) }
}
