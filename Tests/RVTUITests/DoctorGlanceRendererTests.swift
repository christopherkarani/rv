import RVDomain
import RVPresentation
import RVTheme
import RVTUI
import Testing

/// `rv doctor` at a glance: one verdict, four rows, only what is wrong.
struct DoctorGlanceRendererTests {
    static func model(service: DoctorServiceState = .running, hosts: [DoctorHostView]) -> DoctorViewModel {
        DoctorViewModel(
            service: DoctorServiceView(
                state: service, protocolName: "rv.ipc.v1", serviceSemver: "1.0.0" as String?,
                label: "dev.rv.evaluate", fallback: .ready, launchAgent: .loaded),
            packs: DoctorPacksView(enabled: dayOnePackIDs, registry: .ready),
            hosts: hosts, config: .readable)
    }

    static let healthy = model(hosts: [
        DoctorHostView(host: .grok, state: .wired), DoctorHostView(host: .claude, state: .wired),
        DoctorHostView(host: .codex, state: .wired), DoctorHostView(host: .cursor, state: .wired),
        DoctorHostView(host: .pi, state: .missing),
    ])

    /// The fix is a command to copy, painted like every other one.
    @Test func unreadableSettingsShowACommandAndRulesThatDidntLoadAreNamed() {
        var model = Self.healthy
        model.config = .unreadable
        model.service.fallback = .unavailable
        let palette = Palette(for: ColorCapability(colorsEnabled: true))
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: palette)
        #expect(lines.contains("    " + Ink(palette).command("chmod u+rwx ~/.config/rv")))
        #expect(lines.contains { $0.contains("rv's rules didn't load") })
    }

    @Test func healthyIsOneVerdictAndThreeRows() {
        let lines = DoctorGlanceRenderer(machine: "this Mac", version: "rv 0.4.0").render(Self.healthy, palette: colorOffPalette)
        #expect(lines == [
            "rv doctor · on · rv 0.4.0 · this Mac",
            "",
            "✓ rv is guarding this Mac",
            "",
            "  rvd       running",
            "  Agents    4 covered · Claude, Codex, Cursor +1",
            "  Rules     files, git, disk · judge off",
            "",
            "> Everything: rv doctor --details",
        ])
    }

    @Test func rvdsHealthLogShowsUnderItsRowOnlyWhenNotQuiet() {
        var model = Self.healthy
        model.rvdHealth = "1 hang (restarted itself); 40 calls, 2 over 1 s"
        let lines = DoctorGlanceRenderer(machine: "this Mac", version: "rv 0.4.0").render(model, palette: colorOffPalette)
        let row = lines.firstIndex(of: "  rvd       running")
        #expect(row.map { lines[$0 + 1] } == "            last day: 1 hang (restarted itself); 40 calls, 2 over 1 s")
        let quiet = DoctorGlanceRenderer(machine: "this Mac", version: "rv 0.4.0").render(Self.healthy, palette: colorOffPalette)
        #expect(quiet.contains { $0.contains("last day") } == false)
    }

    @Test func rvdsUptimeShowsUnderItsRow() {
        var model = Self.healthy
        model.rvdUptime = "rvd, last 7 days: 99.94% · 2 stalls · 1 self-restart"
        model.rvdHealth = "2 stalls (longest 4.0 s)"
        let lines = DoctorGlanceRenderer(machine: "this Mac", version: "rv 0.4.0").render(model, palette: colorOffPalette)
        let row = lines.firstIndex(of: "  rvd       running")
        // 19 Dec: one grey line under rvd; the last day says the same
        // exits more recently, so the week waits for --details.
        #expect(row.map { lines[$0 + 1] } == "            last day: 2 stalls (longest 4.0 s)")
        #expect(lines.contains { $0.contains("last 7 days") } == false)
        model.rvdHealth = nil
        let week = DoctorGlanceRenderer(machine: "this Mac", version: "rv 0.4.0").render(model, palette: colorOffPalette)
        #expect(row.map { week[$0 + 1] } == "            rvd, last 7 days: 99.94% · 2 stalls · 1 self-restart")
    }

    @Test func aPerfectWeekOfUptimeStaysOutOfTheGlance() {
        var model = Self.healthy
        model.rvdUptime = "rvd, last 7 days: 100%"
        model.rvdUptimePerfect = true
        let lines = DoctorGlanceRenderer(machine: "this Mac", version: "rv 0.4.0").render(model, palette: colorOffPalette)
        #expect(lines.contains { $0.contains("last 7 days") } == false)
    }

    @Test func aDownServiceLeadsWithItsFix() {
        let model = Self.model(service: .down, hosts: [
            DoctorHostView(host: .claude, state: .wired), DoctorHostView(host: .cursor, state: .absentFile),
        ])
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines[0] == "✕ rv isn't guarding this Mac")
        #expect(lines.contains("  ✕ rvd isn't answering  launch agent loaded"))
        #expect(lines.contains("    rv service restart"))
        #expect(lines.contains("  ✕ Cursor lost rv's hook"))
        #expect(lines.contains("    rv setup"))
    }

    @Test func agentsNotInstalledAreNeverAProblem() {
        let model = Self.model(hosts: [DoctorHostView(host: .claude, state: .wired), DoctorHostView(host: .muse, state: .missing)])
        let lines = DoctorGlanceRenderer(machine: "this machine").render(model, palette: colorOffPalette).belowHeader
        #expect(lines[0] == "✓ rv is guarding this machine")
        #expect(lines.contains { $0.contains("Muse") } == false)
    }

    @Test func theTimeIsBracketed() {
        let lines = DoctorGlanceRenderer(machine: "this Mac", seconds: 0.42).render(Self.healthy, palette: colorOffPalette).belowHeader
        #expect(lines[0] == "✓ rv is guarding this Mac [0.4s]")
    }
}

/// 2026-12-11: box helpers from an older rv still running after an update.
struct DoctorGlanceBoxHelperTests {
    static func helper(_ pid: Int32, place: String?, since: String? = nil, attached: Bool? = false) -> DoctorBoxHelper {
        DoctorBoxHelper(
            facts: BoxHelperFacts(
                pid: pid, startSeconds: 1, executablePath: "/usr/local/lib/rv/rv-workspace-host",
                replacedSinceLaunch: true, signatureInvalid: true, otherInstall: false, attached: attached),
            place: place, since: since)
    }

    static func model(_ view: DoctorBoxHelpersView) -> DoctorViewModel {
        var model = DoctorGlanceRendererTests.healthy
        model.boxHelpers = view
        return model
    }

    static let tonight = model(.checked([helper(30590, place: "rv_test"), helper(60269, place: nil, since: "9 Dec")], unreadable: 0))

    @Test func staleHelpersAreTheVerdictTheBoxesRowAndOneFinding() {
        let lines = DoctorGlanceRenderer(machine: "this Mac", version: "rv 0.4.0").render(Self.tonight, palette: colorOffPalette)
        #expect(lines == [
            "rv doctor · rv 0.4.0 · this Mac",
            "",
            "✕ Boxes can't open on this Mac · 1 thing needs you",
            "",
            "  rvd       running",
            "  Agents    4 covered · Claude, Codex, Cursor +1",
            "  Rules     files, git, disk · judge off",
            "  Boxes     can't open · 2 helpers from an older rv",
            "",
            "  ✕ 2 box helpers are still running an older rv",
            "    pid 30590 (rv_test) and pid 60269 (from 9 Dec). The update replaced",
            "    their files, so rv can't trust them. No password needed.",
            "",
            "> Everything: rv doctor --details",
        ])
    }

    @Test func cantOpenIsRed() {
        let palette = Palette(for: ColorCapability(colorsEnabled: true))
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(Self.tonight, palette: palette).belowHeader
        #expect(lines.contains { $0.contains(Ink(palette).bad("can't open")) })
    }

    @Test func aHelperWithAnAgentInItNeedsThePerson() {
        let model = Self.model(.checked([Self.helper(30590, place: "rv_test", attached: true)], unreadable: 0))
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("  ✕ A box helper from an older rv still has rv_test open"))
        #expect(lines.contains("    pid 30590, with an agent still in it. Only rv_test's box is held up."))
        // rv offers to close it after the report; never a raw pid to kill.
        #expect(lines.contains { $0.contains("kill") } == false)
    }

    /// 13 Dec, Chris's Mac: one old helper holds only rv_test, so the
    /// verdict names rv_test, not every box on the Mac.
    @Test func aHelperHoldsOnlyItsOwnFolder() {
        let model = Self.model(.checked([Self.helper(33257, place: "rv_test", since: "11 Dec", attached: true)], unreadable: 0))
        let lines = DoctorGlanceRenderer(machine: "this Mac", version: "rv 0.3.2").render(model, palette: colorOffPalette)
        #expect(lines[0] == "rv doctor · rv 0.3.2 · this Mac")
        #expect(lines[2] == "✕ rv_test's box can't open · 1 thing needs you")
        #expect(lines.contains("  Boxes     rv_test's box can't open · other folders can · 1 helper from an older rv"))
        let palette = Palette(for: ColorCapability(colorsEnabled: true))
        let colored = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: palette).belowHeader
        #expect(colored.contains { $0.contains(Ink(palette).warn("rv_test's box can't open")) })
        #expect(colored.contains { $0.contains(Ink(palette).bad("can't open")) } == false)
        #expect(lines.contains("    pid 33257, from 11 Dec, with an agent still in it. Only rv_test's"))
        #expect(lines.contains("    box is held up."))
    }

    @Test func anUnfinishedRunIsNamedWithWhatToDo() {
        var model = DoctorGlanceRendererTests.healthy
        model.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 2, strandedImages: 0, unattachedImageFiles: 0,
            unfinished: [
                DoctorUnfinishedRun(place: "ncba_demo", path: "~/ncba_demo", since: "19 Nov", blocked: true),
                DoctorUnfinishedRun(place: "site", path: "~/site"),
            ]))
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("  Boxes     2 box runs never finished"))
        #expect(lines.contains("  ◐ A box run in ncba_demo never finished  from 19 Nov"))
        #expect(lines.contains("    rv workspace leftovers"))
        #expect(lines.contains("  ◐ A box run in site never finished"))
        #expect(lines.contains("    rv workspace start --workspace ~/site"))
    }

    /// N20, 14 Dec: folders rv set aside for a box that is gone are shown,
    /// each with the command that opens it; never moved or deleted.
    @Test func foldersSetAsideAreShownWithHowToOpenThem() {
        var model = DoctorGlanceRendererTests.healthy
        model.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 0, strandedImages: 0, unattachedImageFiles: 0,
            parked: [
                DoctorParkedFolder(path: "~/.rv-saved-2E521242F740", since: "14 Jul"),
                DoctorParkedFolder(path: "~/.rv-saved-9014AEF55102"),
            ]))
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains { $0.hasPrefix("  Boxes     ") && $0.hasSuffix("2 folders set aside") })
        #expect(lines.contains("  ◐ 2 folders rv set aside were never put back"))
        #expect(lines.contains("    open ~/.rv-saved-2E521242F740  rv doesn't know its project · from 14 Jul"))
        #expect(lines.contains("    open ~/.rv-saved-9014AEF55102  rv doesn't know its project"))
        #expect(lines.contains { $0.contains("rm ") } == false)
        #expect(lines[0] == "◐ rv is guarding this Mac · 1 thing needs you")
    }

    /// Linux: work that didn't get into its project is said, with where it
    /// is; a run that was cut off is closed, not brought back.
    @Test func linuxSaysWhatABoxLeftBehind() {
        var model = DoctorGlanceRendererTests.healthy
        model.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 0, strandedImages: 0, unattachedImageFiles: 0, copies: [DoctorKeptCopy(path: "~/a", place: "app")]))
        let renderer = DoctorGlanceRenderer(machine: "this machine")
        var lines = renderer.render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("  Boxes     1 kept copy"))
        #expect(lines.contains("  ◐ app's box left work that may not be in the project"))
        #expect(lines.contains("    rv workspace leftovers"))

        model.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 1, strandedImages: 0, unattachedImageFiles: 0,
            unfinished: [DoctorUnfinishedRun(place: "site", path: "~/site")],
            copies: [DoctorKeptCopy(path: "~/a", place: nil), DoctorKeptCopy(path: "~/b", place: "app")]))
        lines = renderer.render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("  ◐ 2 boxes left work that may not be in their projects"))
        #expect(lines.contains("    rv box close ~/site"))
        #expect(lines.contains { $0.contains("workspace start") } == false)
    }

    /// 18 Dec, Chris's Mac right after `rv uninstall`: one "isn't set up"
    /// finding, not ten "lost rv's hook" ones and a missing rvd, each
    /// fixed by the same rv setup. Box leftovers still show.
    @Test func notSetUpIsOneFindingPlusLeftovers() {
        var model = DoctorGlanceRendererTests.healthy
        model.service.state = .notInstalled
        model.hosts = model.hosts.map { DoctorHostView(host: $0.host, state: .absentFile) }
        model.problems = [DoctorProblem(id: "rvd-missing", severity: .fail, summary: "rvd not found", fix: "reinstall rv")]
        model.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 0, strandedImages: 0, unattachedImageFiles: 0,
            parked: [DoctorParkedFolder(path: "~/.rv-saved-2E521242F740", since: "14 Jul")]))
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines[0] == "◐ rv isn't set up on this Mac yet")
        #expect(lines.contains("  ◐ rv isn't set up"))
        #expect(lines.contains { $0.contains("lost rv's hook") || $0.contains("rvd not found") } == false)
        #expect(lines.filter { $0 == "    rv setup" }.count == 1)
        #expect(lines.contains("    open ~/.rv-saved-2E521242F740  rv doesn't know its project · from 14 Jul"))
    }

    /// The doctor mockup's all-good Boxes row; old disk images are a grey
    /// count, never a finding.
    @Test func boxesReadyRowAndOldImagesStayGrey() {
        var model = DoctorGlanceRendererTests.healthy
        model.agentImageReady = "agent image 2026.12.1"
        var lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("  Boxes     ready · agent image 2026.12.1"))
        model.leftovers = .summary(DoctorLeftoversSummary(sessions: 0, strandedImages: 0, unattachedImageFiles: 28))
        lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("  Boxes     ready · agent image 2026.12.1 · 28 old disk images"))
        #expect(lines[0].hasPrefix("✓ rv is guarding this Mac"))
    }

    /// After a yes: not the report again, only what is left (the doctor
    /// mockup's "One is yours:").
    @Test func afterAFixOnlyWhatIsLeftShows() {
        var model = DoctorGlanceRendererTests.healthy
        model.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 1, strandedImages: 0, unattachedImageFiles: 0,
            unfinished: [DoctorUnfinishedRun(place: "rv_test", path: "~/rv_test")]))
        let renderer = DoctorGlanceRenderer(machine: "this Mac")
        let rest = renderer.afterFix(model, palette: colorOffPalette, verdictShown: true)
        #expect(rest.first == "One is yours:")
        #expect(rest.contains("  ◐ A box run in rv_test never finished"))
        #expect(rest.contains("    rv workspace start --workspace ~/rv_test"))
        #expect(rest.contains { $0.hasPrefix("  rvd") || $0.hasPrefix("  Agents") } == false)
        let clean = renderer.afterFix(DoctorGlanceRendererTests.healthy, palette: colorOffPalette, verdictShown: false)
        #expect(clean == ["✓ rv is guarding this Mac"])
        #expect(renderer.afterFix(DoctorGlanceRendererTests.healthy, palette: colorOffPalette, verdictShown: true).isEmpty)
    }

    /// 18 Dec: after a fix, what was on screen above is one line, not
    /// printed again; only what the fix brought prints in full.
    @Test func afterAFixWhatWasShownAboveIsOneLine() {
        var before = DoctorGlanceRendererTests.healthy
        before.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 0, strandedImages: 0, unattachedImageFiles: 0,
            parked: [DoctorParkedFolder(path: "~/.rv-saved-2E52", since: "14 Jul")]))
        var after = before
        after.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 1, strandedImages: 0, unattachedImageFiles: 0,
            unfinished: [DoctorUnfinishedRun(place: "rv_test", path: "~/rv_test")],
            parked: [DoctorParkedFolder(path: "~/.rv-saved-2E52", since: "14 Jul")]))
        let rest = DoctorGlanceRenderer(machine: "this Mac")
            .afterFix(after, before: before, palette: colorOffPalette, verdictShown: true)
        #expect(rest.first == "One is yours:")
        #expect(rest.contains("  ◐ A box run in rv_test never finished"))
        #expect(rest.last == "Still open: A folder rv set aside was never put back")
        #expect(rest.contains { $0.contains("open ~/.rv-saved") } == false)
    }

    /// 19 Dec (build 8): the set-aside folders had no fix. Those rv knows
    /// the old free name of are listed for the one yes; a taken one keeps
    /// its open command.
    @Test func foldersSetAsideGoBackWithTheOneYes() {
        var model = DoctorGlanceRendererTests.healthy
        model.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 0, strandedImages: 0, unattachedImageFiles: 0,
            parked: [
                DoctorParkedFolder(
                    path: "~/.rv-saved-2E52", since: "14 Jul", was: "~/demo",
                    putBack: DoctorPutBack(saved: "/Users/c/.rv-saved-2E52", original: "/Users/c/demo")),
                DoctorParkedFolder(path: "~/.rv-saved-9014", was: "~/rv_test"),
            ]))
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("  ◐ 2 folders rv set aside were never put back"))
        #expect(lines.contains("      ~/demo · set aside 14 Jul"))
        #expect(lines.contains("    open ~/.rv-saved-9014  ~/rv_test is taken"))
        #expect(lines.contains { $0.contains("open ~/.rv-saved-2E52") } == false)
        #expect(lines.contains { $0.contains("rm ") } == false)
    }

    /// 19 Dec: a name from the folder's git remote says so.
    @Test func aGuessedNameSaysWhereItCameFrom() {
        var model = DoctorGlanceRendererTests.healthy
        model.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 0, strandedImages: 0, unattachedImageFiles: 0,
            parked: [
                DoctorParkedFolder(
                    path: "~/.rv-saved-9014", since: "20 Oct", was: "~/Hive",
                    putBack: DoctorPutBack(saved: "/Users/c/.rv-saved-9014", original: "/Users/c/Hive"), guessed: true),
                DoctorParkedFolder(path: "~/.rv-saved-93D4", since: "20 Oct", was: "~/Clank", guessed: true),
            ]))
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("      ~/Hive · named from its contents · set aside 20 Oct"))
        #expect(lines.contains("    open ~/.rv-saved-93D4  looks like Clank, ~/Clank is taken · from 20 Oct"))
    }

    /// 19 Dec: boxes still on are named on the Boxes row.
    @Test func openBoxesAreNamed() {
        let open = (1...3).map { n in
            DoctorBoxHelper(facts: BoxHelperFacts(
                pid: Int32(n), startSeconds: 1, executablePath: "/usr/local/lib/rv/rv-workspace-host",
                replacedSinceLaunch: false, signatureInvalid: false, otherInstall: false, attached: true),
                place: "qa-pi-\(n)")
        }
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(Self.model(.checked(open, unreadable: 0)), palette: colorOffPalette).belowHeader
        #expect(lines.contains("  Boxes     3 boxes on: qa-pi-1, qa-pi-2 +1"))
        var withVMs = Self.model(.checked(open, unreadable: 0))
        withVMs.vmsOn = [
            DoctorVMOn(place: "qa-pi-1", path: "~/qa-pi-1", memoryMiB: 2048, empty: true),
            DoctorVMOn(place: "rv-qa-box-pi", path: "~/rv-qa-box-pi", memoryMiB: 2048, empty: true),
        ]
        withVMs.leftovers = .summary(DoctorLeftoversSummary(sessions: 0, strandedImages: 0, unattachedImageFiles: 0))
        let vmLines = DoctorGlanceRenderer(machine: "this Mac").render(withVMs, palette: colorOffPalette).belowHeader
        #expect(vmLines.contains("  Boxes     4 boxes on, up to 4 GB: qa-pi-1, qa-pi-2 +2"))
        #expect(vmLines.contains("  ◐ rv-qa-box-pi's box VM is still on with nobody in it"))
        #expect(vmLines.contains { $0.contains("qa-pi-1's box VM") } == false)
        #expect(DoctorRepairPlan.plan(withVMs)?.items.last == "Turn off 1 box VM left on")
    }

    /// 19 Dec: observing skips the live proof; wired hooks read as watching.
    @Test func observingWithoutProofsReadsAsWatching() {
        var model = DoctorGlanceRendererTests.healthy
        model.observingAll = true
        model.proofs = nil
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains { $0.hasPrefix("  Agents    4 watching · ") })
        #expect(lines[0].hasPrefix("◐ rv is observing this Mac · nothing stops"))
        #expect(lines.contains { $0.contains("✕") } == false)
    }

    /// 19 Dec: box VMs left on are one finding beside the runs.
    @Test func vmsLeftOnAreOneFinding() {
        var model = DoctorGlanceRendererTests.healthy
        model.boxHelpers = .checked([], unreadable: 0)
        model.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 1, strandedImages: 0, unattachedImageFiles: 0,
            unfinished: [DoctorUnfinishedRun(place: "rv-qa-box-pi", path: "~/rv-qa-box-pi", since: "18 Dec")]))
        model.vmsOn = ["rv-qa-box-pi", "rv_test", "site"].map { DoctorVMOn(place: $0, path: "~/" + $0, memoryMiB: 2048, empty: true) }
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("  ◐ 2 box VMs are still on with nobody in them"))
        #expect(lines.contains("      rv_test and site"))
        // The unfinished run's VM is said under the run, never turned off here.
        #expect(lines.contains { $0.contains("rv-qa-box-pi still has its box VM on, up to 2 GB.") })
        #expect(DoctorRepairPlan.plan(model)?.oneYes.contains(.stopVMs(Array(model.vmsOn.dropFirst()))) == true)
        // A helper scan that couldn't read everything turns nothing off.
        model.boxHelpers = .checked([], unreadable: 1)
        #expect(model.vmsLeftOn.isEmpty)
        model.boxHelpers = .unknown("no list")
        #expect(model.vmsLeftOn.isEmpty)
        model.boxHelpers = nil
        #expect(model.vmsLeftOn.isEmpty)
        // Its own seat list unread, or someone in it: never turned off.
        model.boxHelpers = .checked([], unreadable: 0)
        model.vmsOn = model.vmsOn.map { var vm = $0; vm.empty = false; return vm }
        #expect(model.vmsLeftOn.isEmpty)
        // Box leftovers that couldn't be read: an unfinished run may own it.
        model.vmsOn = model.vmsOn.map { var vm = $0; vm.empty = true; return vm }
        model.leftovers = .notApplicable
        #expect(model.vmsLeftOn.isEmpty)
        var unread = DoctorLeftoversSummary(sessions: 0, strandedImages: 0, unattachedImageFiles: 0)
        unread.runsKnown = false
        model.leftovers = .summary(unread)
        #expect(model.vmsLeftOn.isEmpty)
    }

    /// 19 Dec: a VM whose seat list is gone is said plainly, never turned off.
    @Test func aVMRvCantReadIsSaidNotTurnedOff() {
        /// The finding's words as one line, wrap indents folded.
        func prose(_ lines: [String]) -> String {
            lines.joined(separator: " ").split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        }
        var model = DoctorGlanceRendererTests.healthy
        model.boxHelpers = .checked([], unreadable: 0)
        model.leftovers = .summary(DoctorLeftoversSummary(sessions: 0, strandedImages: 0, unattachedImageFiles: 0))
        model.vmsOn = [DoctorVMOn(place: "rv_test", path: "~/rv_test", memoryMiB: 2048, empty: false, olderRv: true)]
        #expect(model.vmsLeftOn.isEmpty)
        #expect(model.vmsUnsure.map(\.place) == ["rv_test"])
        #expect(model.vmsUnchecked.isEmpty)
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        let text = prose(lines)
        #expect(lines.contains("  ◐ rv_test's box VM is still on"))
        #expect(text.contains("No box is open there, but it's still using up to 2 GB. rv can't tell if anyone is in it, so it asks before turning it off; its files stay."))
        // Which rv started a VM can't be told yet, so no "within a day".
        #expect(text.contains("within a day") == false)
        #expect(lines.contains { $0.contains("nobody in it") } == false)
        // Never in the one yes: its own [y/N] question.
        let plan = DoctorRepairPlan.plan(model)
        #expect(plan?.oneYes.contains { if case .stopVMs = $0 { true } else { false } } != true)
        #expect(plan?.closeVMs.map(\.place) == ["rv_test"])
        #expect(DoctorRepair.acceptsOnlyYes("") == false)
        #expect(DoctorRepair.acceptsOnlyYes("y"))
        #expect(BoxHelperWords.closeVMQuestion(["rv_test"]) == "Turn off rv_test's box VM? If anyone is in it, they stop; its files stay")
        // --details lists every VM still on (it said "none running").
        model.vmsOn[0].since = "03:11"
        let details = DoctorRenderer().render(model, palette: colorOffPalette)
        #expect(details.contains { $0.contains("Box VMs") })
        #expect(details.contains { $0.contains("~/rv_test") && $0.contains("can't tell if anyone is in it") })
        #expect(details.contains { $0.contains("up to 2 GB · on since 03:11") })
        // A damaged box log may hide an unfinished run: no question, said why.
        var unread = DoctorLeftoversSummary(sessions: 0, strandedImages: 0, unattachedImageFiles: 0)
        unread.runsKnown = false
        model.leftovers = .summary(unread)
        #expect(model.vmsUnsure.isEmpty)
        #expect(model.vmsUnchecked.map(\.place) == ["rv_test"])
        #expect(DoctorRepairPlan.plan(model)?.closeVMs.isEmpty != false)
        let unchecked = prose(DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader)
        #expect(unchecked.contains("rv couldn't read everything it needs to check it, so it leaves it alone."))
        #expect(unchecked.contains("No box is open there") == false)
        // A process rv couldn't read may be its helper: the same.
        model.leftovers = .summary(DoctorLeftoversSummary(sessions: 0, strandedImages: 0, unattachedImageFiles: 0))
        model.boxHelpers = .checked([], unreadable: 1)
        #expect(model.vmsUnsure.isEmpty)
        #expect(model.vmsUnchecked.map(\.place) == ["rv_test"])
        // Its own box's helper still runs: that is an open box, not a finding.
        model.boxHelpers = .checked([DoctorBoxHelper(facts: BoxHelperFacts(
            pid: 1, startSeconds: 1, executablePath: "/usr/local/lib/rv/rv-workspace-host",
            replacedSinceLaunch: false, signatureInvalid: false, otherInstall: false, attached: true),
            place: "rv_test")], unreadable: 0)
        #expect(model.vmsUnsure.isEmpty)
        #expect(model.vmsUnchecked.isEmpty)
    }

    /// 19 Dec, build 9 on Chris's Mac: closing three boxes reprinted the
    /// set-aside block (4 → 2 folders) and three run blocks. Now: the new
    /// runs are one finding; what was above, changed or not, is one line.
    @Test func afterClosingBoxesOnlyTheNewRunsPrint() {
        func folder(_ token: String, back: Bool) -> DoctorParkedFolder {
            DoctorParkedFolder(
                path: "~/.rv-saved-\(token)", was: "~/\(token)",
                putBack: back ? DoctorPutBack(saved: "/Users/c/.rv-saved-\(token)", original: "/Users/c/\(token)") : nil)
        }
        let old = DoctorUnfinishedRun(place: "rv-qa-box-pi", path: "~/rv-qa-box-pi", since: "18 Dec")
        var before = DoctorGlanceRendererTests.healthy
        before.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 1, strandedImages: 0, unattachedImageFiles: 0, unfinished: [old],
            parked: [folder("cbT", back: true), folder("Hive", back: true), folder("Clank", back: false), folder("B1CC", back: false)]))
        var after = before
        after.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 4, strandedImages: 0, unattachedImageFiles: 0,
            unfinished: [old] + ["rv_test", "qa-pi-3", "qa-pi-4"].map { DoctorUnfinishedRun(place: $0, path: "~/" + $0) },
            parked: [folder("Clank", back: false), folder("B1CC", back: false)]))
        let rest = DoctorGlanceRenderer(machine: "this Mac")
            .afterFix(after, before: before, palette: colorOffPalette, verdictShown: true)
        #expect(rest.first == "One is yours:")
        #expect(rest.contains("  ◐ 3 box runs never finished"))
        #expect(rest.contains("    rv workspace start --workspace ~/qa-pi-3"))
        #expect(rest.contains { $0.contains("folders rv set aside") } == false)
        #expect(rest.contains { $0.contains("rv-qa-box-pi") } == false)
        #expect(rest.last == "Still open: 2 things from above")
        #expect(rest.count <= 10)
    }

    @Test func oneFolderSetAsideReadsAsOne() {
        var model = DoctorGlanceRendererTests.healthy
        model.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 0, strandedImages: 0, unattachedImageFiles: 0,
            parked: [DoctorParkedFolder(path: "/Volumes/work/.rv-saved-ABC")]))
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("  ◐ A folder rv set aside was never put back"))
        // 19 Dec: B1CC held only marker.txt; say rv doesn't know its project.
        #expect(lines.contains("    open /Volumes/work/.rv-saved-ABC  rv doesn't know its project"))
    }

    @Test func anUnknownScanIsShownNotHidden() {
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(Self.model(.unknown("no list")), palette: colorOffPalette).belowHeader
        #expect(lines[0] == "✓ rv is guarding this Mac")
        #expect(lines.contains("  Boxes     couldn't check running helpers"))
    }

    @Test func otherFailuresKeepTheirVerdict() {
        var model = Self.tonight
        model.config = .unreadable
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines[0] == "✕ rv is running, but 2 things need you")
    }

    @Test func detailsListEveryHelperTrustedOrNot() {
        let view = DoctorBoxHelpersView.checked([
            Self.helper(30590, place: "rv_test"),
            DoctorBoxHelper(facts: BoxHelperFacts(
                pid: 7, startSeconds: 1, replacedSinceLaunch: false, signatureInvalid: false, otherInstall: false,
                attached: true), place: "app"),
            DoctorBoxHelper(facts: BoxHelperFacts(pid: 8, startSeconds: 1, attached: nil)),
        ], unreadable: 2)
        let lines = DoctorRenderer().render(Self.model(view), palette: colorOffPalette)
        #expect(lines.contains("  Box helpers"))
        #expect(lines.contains("  ◦  pid 30590 (rv_test)  not trusted: its file was replaced since it started; code signing refuses it"))
        #expect(lines.contains("     fix: rv doctor stops it"))
        #expect(lines.contains("  •  pid 7 (app)  trusted · agent attached"))
        #expect(lines.contains("  ◦  pid 8  unknown: a check could not answer · attachment unknown"))
        #expect(lines.contains("    2 processes could not be read; a helper among them would not show here"))
        let unknown = DoctorRenderer().render(Self.model(.unknown("rv could not list this user's processes")), palette: colorOffPalette)
        #expect(unknown.contains("    unknown: rv could not list this user's processes"))
    }
}

/// Proof calls and lost hooks at a glance.
struct DoctorGlanceProofTests {
    static let ten: [HookHost] = [.claude, .codex, .cursor, .antigravity, .opencode, .grok, .pi, .openclaw, .hermes, .muse]

    static func model(proofs: [HookProofResult], lost: [HookHost] = []) -> DoctorViewModel {
        var model = DoctorGlanceRendererTests.model(hosts: ten.map { DoctorHostView(host: $0, state: .wired) })
        model.proofs = proofs
        model.lostHooks = lost
        return model
    }

    @Test func tenProvedReadsAsTheDesign() {
        let model = Self.model(proofs: Self.ten.map { HookProofResult(host: $0, outcome: .proved, milliseconds: 40) })
        let lines = DoctorGlanceRenderer(machine: "this Mac", seconds: 0.9, version: "rv 0.4.1")
            .render(model, palette: colorOffPalette)
        #expect(lines[0] == "rv doctor · on · rv 0.4.1 · this Mac")
        #expect(lines[2] == "✓ rv is guarding this Mac · proved just now [0.9s]")
        #expect(lines.contains("  Agents    10 proved · Claude, Codex, Cursor +7"))
        #expect(model.isHealthy)
    }

    @Test func aHookThatDidntStopIsAFailFindingWithSetup() {
        var proofs = Self.ten.map { HookProofResult(host: $0, outcome: .proved, milliseconds: 40) }
        proofs[1].outcome = .timedOut
        let model = Self.model(proofs: proofs)
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines[0] == "✕ rv isn't guarding 1 agent")
        #expect(lines.contains("  Agents    9 of 10 proved · Claude, Cursor, Antigravity +6"))
        #expect(lines.contains("  ✕ Codex's hook didn't stop rm -rf ~  it timed out after 3s"))
        #expect(lines.contains("    rv setup"))
        #expect(model.isHealthy == false)
        #expect(DoctorRepair.plan(model) == .setup)
    }

    @Test(arguments: [
        (HookProofOutcome.answeredAllow, "it answered allow"),
        (.couldNotRun, "it couldn't run"),
        (.answeredAsk, "it asked instead of stopping"),
    ])
    func eachFailureSaysWhy(outcome: HookProofOutcome, detail: String) {
        let model = Self.model(proofs: [HookProofResult(host: .claude, outcome: outcome, milliseconds: 1)])
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("  ✕ Claude Code's hook didn't stop rm -rf ~  \(detail)"))
        #expect(lines.contains("  Agents    0 of 1 proved"))
    }

    /// 18 Dec on Chris's Mac: with `rv observe on`, every proof answered
    /// allow and doctor said ten hooks were broken. Observe lets them run.
    @Test func observeOnReadsAsWatchingNotAsBrokenHooks() {
        var model = Self.model(proofs: Self.ten.map { HookProofResult(host: $0, outcome: .answeredAllow, milliseconds: 30) })
        model.observingAll = true
        let lines = DoctorGlanceRenderer(machine: "this Mac", version: "rv 0.4.1").render(model, palette: colorOffPalette)
        #expect(lines[2] == "◐ rv is observing this Mac · nothing stops")
        #expect(lines.contains("  Agents    10 watching · Claude, Codex, Cursor +7"))
        #expect(lines.contains { $0.contains("didn't stop") } == false)
        #expect(lines.contains("> Guard again: rv observe off"))
        #expect(DoctorRepair.plan(model) == nil)
    }

    /// Observe on doesn't hide a hook that couldn't run.
    @Test func observeOnStillShowsAHookThatCouldntRun() {
        var proofs = Self.ten.map { HookProofResult(host: $0, outcome: .answeredAllow, milliseconds: 30) }
        proofs[1].outcome = .couldNotRun
        var model = Self.model(proofs: proofs)
        model.observingAll = true
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines[0] == "✕ rv is observing this Mac, but can't see 1 agent")
        #expect(lines.contains("  ✕ Codex's hook didn't stop rm -rf ~  it couldn't run"))
    }

    /// The same failure in many agents is one finding with one fix.
    @Test func manyHooksThatDidntStopAreOneFinding() {
        let model = Self.model(proofs: Self.ten.map { HookProofResult(host: $0, outcome: .answeredAllow, milliseconds: 30) })
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines[0] == "✕ rv isn't guarding 10 agents")
        #expect(lines.contains("  ✕ 10 agents' hooks didn't stop rm -rf ~  it answered allow"))
        #expect(lines.filter { $0 == "    rv setup" }.count == 1)
        #expect(lines.contains { $0.contains("Claude Code, Codex, Cursor") })
    }

    @Test func aLostHookIsAFailFindingWithSetup() {
        var model = DoctorGlanceRendererTests.model(hosts: [
            DoctorHostView(host: .claude, state: .missing), DoctorHostView(host: .codex, state: .wired),
        ])
        model.lostHooks = [.claude]
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines[0] == "✕ rv isn't guarding 1 agent")
        #expect(lines.contains("  ✕ Claude Code lost rv's hook  rv set it up before, and the hook is gone"))
        #expect(lines.contains("    rv setup"))
        #expect(model.isHealthy == false)
        #expect(DoctorRepair.plan(model) == .setup)
    }

    /// Its settings are still there, without rv's hook: the agent runs
    /// without asking, so a script reading the exit code must hear it too.
    @Test func aStrippedHookFailsDoctorOnceEverywhere() {
        var model = DoctorGlanceRendererTests.model(hosts: [
            DoctorHostView(host: .claude, state: .absentFile), DoctorHostView(host: .codex, state: .wired),
        ])
        #expect(model.isHealthy, "an agent rv never wired is setup's to offer")
        model.strippedHooks = [.claude]
        #expect(model.isHealthy == false)
        let payload = doctorRobotPayload(from: model)
        #expect(payload.lostHooks == ["claude"])
        #expect(payload.problems?.filter { $0.id == "hook-lost" }.map(\.fix) == ["rv setup"])
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette)
        #expect(lines.filter { $0.contains("lost rv's hook") }.count == 1)
    }

    @Test func detailsListEveryProof() {
        var proofs = Self.ten.prefix(2).map { HookProofResult(host: $0, outcome: .proved, milliseconds: 41) }
        proofs[1].outcome = .answeredAllow
        let model = Self.model(proofs: Array(proofs), lost: [.muse])
        let lines = DoctorRenderer().render(model, palette: colorOffPalette)
        #expect(lines.contains { $0.contains("Claude") && $0.contains("stopped · 41 ms") })
        #expect(lines.contains { $0.contains("Codex") && $0.contains("it answered allow") })
        #expect(lines.contains { $0.contains("Muse") && $0.contains("lost rv's hook") })
    }

    @Test func robotCarriesProofsAndLostHooks() throws {
        let model = Self.model(
            proofs: [HookProofResult(host: .claude, outcome: .proved, milliseconds: 41),
                     HookProofResult(host: .codex, outcome: .timedOut, milliseconds: 3000)],
            lost: [.cursor])
        let payload = doctorRobotPayload(from: model)
        #expect(payload.proofs?.map(\.outcome) == ["proved", "timed-out"])
        #expect(payload.proofs?.map(\.proved) == [true, false])
        #expect(payload.lostHooks == ["cursor"])
        #expect(payload.problems?.contains { $0.id == "hook-not-proved" && $0.fix == "rv setup" } == true)
        #expect(payload.problems?.contains { $0.id == "hook-lost" } == true)
        #expect(payload.isHealthy == false)
    }
}

/// PR 7's checks: each in its row, its finding with its fix.
struct DoctorGlanceMoreChecksTests {
    static let pin = DoctorMoreCheck(
        id: "trust-pin", row: .boxes, severity: .fail, what: "This Mac trusts a different rv build",
        body: ["pinned: a development build (cdhash 3f9a…)", "this rv: Developer ID, Bebop (5V273URY46), signature valid"],
        detail: "the trust file", rowNote: "the pin doesn't trust this rv", tier: .password)

    @Test func aFailingPinIsTheBoxesVerdict() {
        var model = DoctorGlanceRendererTests.healthy
        model.checks = [Self.pin]
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines[0] == "✕ Boxes can't open on this Mac · 1 thing needs you")
        #expect(lines.contains("  Boxes     can't open · the pin doesn't trust this rv"))
        #expect(lines.contains("  ✕ This Mac trusts a different rv build"))
        #expect(lines.contains("    pinned: a development build (cdhash 3f9a…)"))
        #expect(lines.contains("    this rv: Developer ID, Bebop (5V273URY46), signature valid"))
    }

    @Test func aJudgeNoteSitsInTheRulesRow() {
        var model = DoctorGlanceRendererTests.healthy
        model.judgeEnabled = true
        model.judgeLive = true
        model.checks = [DoctorMoreCheck(
            id: "judge-pool", row: .rules, severity: .warn, what: "Judge is on but not answering",
            detail: "judge on", rowNote: "judge not answering", tier: .oneYes, action: .restartJudge)]
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines[0] == "◐ rv is guarding this Mac · 1 thing needs you")
        #expect(lines.contains("  Rules     files, git, disk · judge on · judge not answering"))
        #expect(lines.contains("  ◐ Judge is on but not answering"))
    }

    @Test func aTypedFixIsACommand() {
        var model = DoctorGlanceRendererTests.healthy
        model.checks = [DoctorMoreCheck(
            id: "login-expired-codex", row: .boxes, severity: .warn, what: "Codex's sign-in expired",
            detail: "x", rowNote: "a login expired", fix: "rv auth codex login", fixIsCommand: true, tier: .you)]
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette).belowHeader
        #expect(lines.contains("  Boxes     a login expired"))
        #expect(lines.contains("    rv auth codex login"))
    }

    @Test func detailsListEachCheck() {
        var model = DoctorGlanceRendererTests.healthy
        model.checks = [Self.pin]
        let lines = DoctorRenderer().render(model, palette: colorOffPalette)
        #expect(lines.contains("  Checks"))
        #expect(lines.contains("  ◦  [boxes] This Mac trusts a different rv build · the trust file"))
    }
}

extension Array where Element == String {
    /// The glance under its ` rv  doctor` header and the gap after it.
    fileprivate var belowHeader: [String] { Array(dropFirst(2)) }
}
