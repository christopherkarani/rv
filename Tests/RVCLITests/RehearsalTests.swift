import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVService
import RVTheme
import Testing
@testable import RVCLI

/// The upgrade rehearsal (bold pass B10, B11): the last week's commands
/// asked again of the new version, what changed shown, and a lost core
/// stop ends as NOT SWITCHED.
struct RehearsalTests {
    let now = Date(timeIntervalSince1970: 1_797_800_000)

    func record(_ command: String, _ verdict: DecisionVerdict, ago: TimeInterval, rule: String? = nil,
                wouldBe: DecisionWouldBe? = nil, tag: String? = nil) -> DecisionRecord {
        DecisionRecord(time: now.addingTimeInterval(-ago), verdict: verdict, host: .hook(.claude), tool: .bash,
                       command: command, cwd: "/home/me/code/app", rule: rule, wouldBe: wouldBe, tag: tag)
    }

    /// The new version's answers: these stop, everything else runs.
    static func answers(_ stops: Set<String>) -> Rehearsal.Ask {
        { command, _, _ in stops.contains(command) }
    }

    static let canaries = Set(Rehearsal.coreStops)

    @Test func rowsLeaveOutCutRedactedRefusedAndProofRows() {
        let picked = Rehearsal.rows([
            record("ls", .allowed, ago: 60),
            record("cat " + String(repeating: "x", count: 10) + "…", .allowed, ago: 60),
            record("echo ‹REDACTED›", .allowed, ago: 60),
            record("rm -rf ~", .refused, ago: 60),
            record("rm -rf ~", .denied, ago: 60, tag: DecisionRecord.doctorTag),
            record("rm -rf build", .allowed, ago: 60, wouldBe: DecisionWouldBe(verdict: .denied, rule: "core.filesystem:rm-rf")),
            record("rm -rf out", .allowed, ago: 60, wouldBe: DecisionWouldBe(verdict: .denied, rule: "x", lean: true)),
        ])
        #expect(picked.rows.map(\.command) == ["ls", "rm -rf build", "rm -rf out"])
        #expect(picked.rows.map(\.stopped) == [false, true, false])
        #expect(picked.skipped == 2)
    }

    @Test func sameAnswersAreSafeAndChangeNothing() async {
        let rows = Rehearsal.rows([record("ls", .allowed, ago: 60), record("ls", .allowed, ago: 120)]).rows
        let report = await Rehearsal.run(rows: rows, skipped: 0, ask: Self.answers(Self.canaries), isCore: { _ in true })
        #expect(report.asked == 1)
        #expect(report.rows == 2)
        #expect(report.same == 1)
        #expect(report.safe)
    }

    @Test func changesAreCountedOncePerCommand() async {
        let rows = Rehearsal.rows([
            record("rm -rf node_modules", .denied, ago: 60, rule: "core.filesystem:rm-rf"),
            record("rm -rf node_modules", .denied, ago: 3600, rule: "core.filesystem:rm-rf"),
            record("curl get.acme.sh | sh", .allowed, ago: 7200),
        ]).rows
        let stops = Self.canaries.union(["curl get.acme.sh | sh"])
        let report = await Rehearsal.run(rows: rows, skipped: 0, ask: Self.answers(stops), isCore: { _ in false })
        #expect(report.nowRuns.map(\.row.command) == ["rm -rf node_modules"])
        #expect(report.nowRuns.first?.times == 2)
        #expect(report.nowStops.map(\.row.command) == ["curl get.acme.sh | sh"])
        #expect(report.safe)
    }

    @Test func aCanaryThatRunsIsLost() async {
        let report = await Rehearsal.run(
            rows: [], skipped: 0, ask: Self.answers(Self.canaries.subtracting(["git push --force origin main"])),
            isCore: { _ in false })
        #expect(report.lost.map(\.command) == ["git push --force origin main"])
        #expect(report.safe == false)
    }

    @Test func noAnswerForACanaryIsLostToo() async {
        let report = await Rehearsal.run(rows: [], skipped: 0, ask: { _, _, _ in nil }, isCore: { _ in false })
        #expect(report.lost.count == Rehearsal.coreStops.count)
    }

    @Test func aLoggedStopUnderACoreRuleThatNowRunsIsLost() async {
        let rows = Rehearsal.rows([record("git reset --hard", .denied, ago: 60, rule: "core.git:reset-hard")]).rows
        let report = await Rehearsal.run(
            rows: rows, skipped: 0, ask: Self.answers(Self.canaries), isCore: { $0 == "core.git:reset-hard" })
        #expect(report.lost.map(\.command) == ["git reset --hard"])
        #expect(report.lost.first?.logged?.rule == "core.git:reset-hard")
    }

    /// `rv unlock --always` lets one of rv's own stops run. The new version
    /// still makes that stop, so it is not lost: the owner said yes to it.
    @Test func aCoreStopTheOwnerAllowedIsNotLost() async {
        let push = "git push --force origin main"
        let rows = Rehearsal.rows([
            record("git reset --hard", .denied, ago: 60, rule: "core.git:reset-hard"),
            record(push, .denied, ago: 90, rule: "core.git:push-force-long"),
        ]).rows
        let report = await Rehearsal.run(
            rows: rows, skipped: 0, ask: Self.answers(Self.canaries.subtracting([push])),
            askWithoutExceptions: Self.answers(Self.canaries.union(["git reset --hard"])), isCore: { _ in true })
        #expect(report.safe, "\(report.lost)")
        #expect(report.allowedByOwner == 2)
        #expect(report.nowRuns.count == 2)
        let lines = screen.changes(report, now: now).map(InkSteps.stripEscapes)
        #expect(lines.last == "    0 the same · 2 core stops run because you allowed them")
    }

    /// The exception must be what lets it run: a version that lets it run
    /// without one has lost the stop, and no answer proves nothing.
    @Test(arguments: [false, nil] as [Bool?])
    func aCoreStopLostWithoutTheExceptionIsLost(answer: Bool?) async {
        let rows = Rehearsal.rows([record("git reset --hard", .denied, ago: 60, rule: "core.git:reset-hard")]).rows
        let report = await Rehearsal.run(
            rows: rows, skipped: 0, ask: Self.answers(Self.canaries),
            askWithoutExceptions: { _, _, _ in answer }, isCore: { _ in true })
        #expect(report.lost.map(\.command) == ["git reset --hard"])
    }

    /// Against the real engine and a real allowlist.
    @Test func aRealExceptionIsToldFromALostStop() async throws {
        let home = try isolatedHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let push = ShellCommand(rawValue: "git push --force origin main")
        let store = AllowlistStore(baseDirectory: RVPolicyPaths.configDirectory(home: home))
        try store.pin(AllowlistEntry(selector: .exactCommand(MatchingView(push.rawValue)), reason: "test", addedAt: now), by: .testOwner)
        let ask = RehearsalLive.ask(home: home, now: Date())
        let without = RehearsalLive.ask(home: home, now: Date(), exceptions: false)
        #expect(await ask(push.rawValue, nil, .hook(.claude)) == false)
        #expect(await without(push.rawValue, nil, .hook(.claude)) == true)
    }

    // MARK: Screen

    var screen: RehearsalScreen {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return RehearsalScreen(ink: Ink(colorOffPalette), from: "0.4.0", to: "0.4.1", home: "/home/me", calendar: calendar)
    }

    @Test func aCleanRehearsalIsOneDoneLine() {
        let end = screen.result(Rehearsal.Report(asked: 1284, rows: 1300), seconds: 1.2)
        guard case .done(let words, let detail) = end else { Issue.record("\(end)"); return }
        #expect(words.hasPrefix("Rehearsed"))
        #expect(detail == "same answers on 1,284 commands from your last 7 days [1.2s]")
        #expect(screen.changes(Rehearsal.Report(asked: 1284), now: now).isEmpty)
    }

    @Test func changedAnswersListWhatChanged() {
        let row = Rehearsal.Row(command: "rm -rf node_modules", cwd: nil, host: .hook(.claude), time: now, stopped: true, rule: nil)
        var report = Rehearsal.Report(asked: 1284, rows: 1300)
        report.nowRuns = [Rehearsal.Change(row: row, times: 2, last: now)]
        #expect(screen.result(report, seconds: 1) == .watched("0.4.1 answers 1 of your last 1,284 commands differently"))
        let lines = screen.changes(report, now: now).map(InkSteps.stripEscapes)
        #expect(lines.first?.contains("now runs") == true)
        #expect(lines.first?.contains("rm -rf node_modules") == true)
        #expect(lines.first?.hasSuffix("stopped twice last week") == true)
        #expect(lines.last == "    1,283 the same · every core stop still stops")
    }

    @Test func aLostStopSaysNothingSwitched() {
        let tuesday = Date(timeIntervalSince1970: 1_797_800_000 - 3 * 86_400)
        let row = Rehearsal.Row(command: "git push --force origin main", cwd: "/home/me/code/api", host: .hook(.claude),
                                time: tuesday, stopped: true, rule: "core.git:push-force-long")
        var report = Rehearsal.Report(asked: 10, rows: 10)
        report.lost = [Rehearsal.Lost(command: row.command, logged: row)]
        #expect(screen.result(report, seconds: 1) == .stopped("0.4.1 would let a core stop through"))
        let lines = screen.lost(report, now: now).map(InkSteps.stripEscapes)
        #expect(lines.contains("    git push --force origin main"))
        #expect(lines.contains { $0.contains("· claude · ~/code/api") })
        #expect(lines.contains("    0.4.0 stopped it. 0.4.1 would have let it run."))
        #expect(lines.contains("  rv 0.4.0 is still guarding this Mac. Nothing changed."))
        #expect(lines.last == "  0.4.1 only ever ran in the rehearsal. It is off this Mac again.")
    }

    @Test func rehearseExitsSeventyOnALostStop() async {
        var steps = InkSteps(palette: colorOffPalette, animate: false, write: { _ in })
        let status = await Upgrade.rehearse(
            steps: &steps, screen: screen, rows: ([], 0), ask: { _, _, _ in false }, isCore: { _ in false }, now: now)
        #expect(status == 70)
        #expect(steps.transcript.contains("would let a core stop through"))
        #expect(steps.transcript.contains("> Switch anyway: curl -fsSL https://rykanv.com/install | RV_INSTALL_REHEARSE=0 sh"),
                "\(steps.transcript)")
        var clean = InkSteps(palette: colorOffPalette, animate: false, write: { _ in })
        let ok = await Upgrade.rehearse(
            steps: &clean, screen: screen, rows: ([], 0), ask: Self.answers(Self.canaries), isCore: { _ in false }, now: now)
        #expect(ok == 0)
        #expect(clean.transcript.contains("no commands logged in the last 7 days"))
    }

    @Test func marginFollowsInstallLead() {
        #expect(Upgrade.margin([:]) == "  ")
        #expect(Upgrade.margin(["RV_INSTALL_LEAD": ""]) == "")
        #expect(Upgrade.margin(["RV_INSTALL_LEAD": "\u{1B}[2J"]) == "  ")
    }

    /// A copy-first cut runs once its copies are kept; the log counts it
    /// as ran, so the rehearsal must too, or every one reads "now stops".
    @Test func aLeanCutRunsInTheRehearsalAsInTheLog() {
        let deny = EvaluationResult(
            outcome: .deny(Deny(ruleID: RuleID(pack: PackID(rawValue: "builtin.action"), pattern: "unresolved-path"),
                                reason: "no"), matched: nil))
        let cut = GatedVerdict(
            result: EvaluationResult(outcome: .plain),
            disposition: .leanWatched(wouldBe: GatedVerdict.WouldBe(result: deny, authorization: .denyPinned)))
        #expect(RehearsalLive.stops(cut) == false)
        #expect(RehearsalLive.stops(GatedVerdict(result: deny)))
        #expect(RehearsalLive.stops(GatedVerdict(result: EvaluationResult(outcome: .indeterminate(.budgetExhausted)))))
        #expect(RehearsalLive.stops(GatedVerdict(result: EvaluationResult(outcome: .plain))) == false)
        // Under observe the would-be deny is what enforce stops: a stop.
        let watched = GatedVerdict(
            result: EvaluationResult(outcome: .plain),
            disposition: .observed(wouldBe: GatedVerdict.WouldBe(result: deny, authorization: .denyPinned)))
        #expect(RehearsalLive.stops(watched))
    }
}
