import RVDomain
import RVPresentation
import RVTheme
@testable import RVTUI
import Testing

/// 22 Dec, build 29 on Chris's Mac: doctor printed the same lines at 80
/// and 110 columns, and at 80 eight ran past the edge. Lines now fit the
/// terminal, broken between words.
struct DoctorGlanceFitTests {
    /// Chris's Mac on 19 Dec, as build 29 showed it.
    static var crowded: DoctorViewModel {
        var model = DoctorGlanceRendererTests.healthy
        model.observingAll = true
        model.rvdHealth = "17 unexpected exits, 11 restarts by you, about 10 min unanswered; 3511 calls, 3 over 1 s"
        model.boxHelpers = .checked([], unreadable: 0)
        model.vmsOn = ["qa-pi-4", "qa-pi-3", "rv_test", "rv-qa-box-pi"].map {
            DoctorVMOn(place: $0, path: "~/" + $0, memoryMiB: 2048)
        }
        model.agentImageReady = "agent image 2026.12.1"
        model.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 3, strandedImages: 3, unattachedImageFiles: 1,
            unfinished: ["rv-qa-box-pi", "qa-pi-3", "qa-pi-4"].map { DoctorUnfinishedRun(place: $0, path: "~/" + $0) },
            parked: [
                DoctorParkedFolder(path: "~/.rv-saved-93D448226487", since: "20 Oct", was: "~/Clank", guessed: true),
                DoctorParkedFolder(path: "~/.rv-saved-B1CCEF43BE50", since: "3 Oct"),
            ]))
        return model
    }

    static func words(_ lines: [String]) -> [String] {
        lines.flatMap { $0.split(separator: " ").map(String.init) }.filter { $0 != "·" }
    }

    @Test(arguments: [80, 72, 60])
    func everyLineFitsAndNoWordIsCut(columns: Int) {
        let model = Self.crowded
        let wide = DoctorGlanceRenderer(machine: "this Mac", width: 200).render(model, palette: colorOffPalette)
        let narrow = DoctorGlanceRenderer(machine: "this Mac", width: columns).render(model, palette: colorOffPalette)
        // No line past the edge, except one word too long for any line.
        for line in narrow where Ink.visibleWidth(line) > columns {
            #expect(line.trimmingLeadingSpaces.contains(" ") == false, "\(columns) cols: \(line)")
        }
        // The same words, whole, in the same order.
        #expect(Self.words(Array(narrow.dropFirst())) == Self.words(Array(wide.dropFirst())))
    }

    @Test func wideTerminalsUseTheRoom() {
        let at80 = DoctorGlanceRenderer(machine: "this Mac", width: 80).render(Self.crowded, palette: colorOffPalette)
        let at110 = DoctorGlanceRenderer(machine: "this Mac", width: 110).render(Self.crowded, palette: colorOffPalette)
        #expect(at80 != at110)
        #expect(at110.count < at80.count)
        #expect(at110.allSatisfy { Ink.visibleWidth($0) <= DoctorGlanceFit.widest })
    }

    @Test func aRowBreaksAtItsDotsAndHangsUnderItsValue() throws {
        let lines = DoctorGlanceRenderer(machine: "this Mac", width: 80).render(Self.crowded, palette: colorOffPalette)
        let boxes = try #require(lines.firstIndex { $0.hasPrefix("  Boxes     ") })
        #expect(lines[boxes + 1].hasPrefix(String(repeating: " ", count: 12)))
        #expect(lines[boxes].hasSuffix("·") == false)
        #expect(lines[boxes + 1].dropFirst(12).hasPrefix("·") == false)
        // The last day's line hangs under the rvd row's value too.
        let lastDay = try #require(lines.firstIndex { $0.contains("last day:") })
        #expect(lines[lastDay + 1].hasPrefix(String(repeating: " ", count: 12)))
    }

    /// 22 Dec at 110 columns: `box` and `finished` alone on a line.
    @Test func noOneWordLastLine() {
        let line = "  ✕ /private/tmp/rv-containment-56B014C4/repo/ws is hidden under an old box"
        let lines = DoctorGlanceFit.fit(line, width: 72, hang: 4)
        #expect(lines.count == 2)
        #expect(lines.last == "    old box")
        #expect(lines.allSatisfy { Ink.visibleWidth($0) <= 72 })
    }

    /// 22 Dec at 110 columns: the last day's line left `over 1 s` alone.
    @Test func aClauseBreaksAtItsSemicolon() {
        let line = "            last day: 3 unexpected exits, 4 restarts by you, about 103 min unanswered; 1810 calls, 0 over 1 s"
        let lines = DoctorGlanceFit.fit(line, width: 100, hang: 12)
        #expect(lines == [
            "            last day: 3 unexpected exits, 4 restarts by you, about 103 min unanswered;",
            "            1810 calls, 0 over 1 s",
        ])
    }

    /// 22 Dec, Pantaa_Website: a Claude whose window was gone held the box,
    /// rv claude there gave up after 45 s, and doctor said only "1 box on".
    @Test func aBoxWithAnAgentWhoseWindowIsGoneIsSaid() {
        var model = DoctorGlanceRendererTests.healthy
        model.windowless = [DoctorWindowlessBox(
            place: "CodingProjects/Pantaa_Website", path: "~/CodingProjects/Pantaa_Website", agents: ["claude"])]
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette)
        #expect(lines.contains("  ◐ CodingProjects/Pantaa_Website's box still runs claude with no window"))
        #expect(lines.joined(separator: " ").split(separator: " ").joined(separator: " ")
            .contains("Its window is gone, so a new rv claude there can't get in. End it from that folder; its work lands:"))
        #expect(lines.contains("    cd ~/CodingProjects/Pantaa_Website && rv box done"))
        #expect(lines.contains { $0.contains("1 thing needs you") })
        #expect(DoctorGlanceRenderer.shellPath("~/My Site") == "~/'My Site'")
        #expect(DoctorGlanceRenderer.shellPath("~/it's") == "~/'it'\\''s'")
    }

    @Test func aBrokenColouredLineCarriesItsColour() {
        let grey = "\u{1B}[90m"
        let line = "  rvd       " + grey + "running · answers in 31 ms · last day: 17 unexpected exits, 11 restarts" + DoctorGlanceFit.reset
        let lines = DoctorGlanceFit.fit(line, width: 40, hang: 12)
        #expect(lines.count > 1)
        #expect(lines.dropLast().allSatisfy { $0.hasSuffix(DoctorGlanceFit.reset) })
        #expect(lines.dropFirst().allSatisfy { $0.dropFirst(12).hasPrefix(grey) })
        #expect(lines.allSatisfy { Ink.visibleWidth($0) <= 40 })
    }
}

private extension String {
    var trimmingLeadingSpaces: Substring { drop { $0 == " " } }
}
