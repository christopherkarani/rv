import Foundation
import RVDomain
import RVHistory
import RVIPC
import RVPolicy
import RVPresentation
import RVService
import RVTheme
import Synchronization
import Testing
@testable import RVCLI

/// Bare `rv` on a terminal (C4): four lines and the next command.
@Suite("StatusCommand")
struct StatusCommandTests {
    private static let now = Date(timeIntervalSince1970: 1_764_252_000)  // a fixed afternoon, UTC

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private static func render(_ inputs: StatusInputs) -> String {
        StatusRun.text(inputs, now: now, calendar: utc, palette: colorOffPalette)
    }

    private static let watchedPush = StatusEvent(
        time: now.addingTimeInterval(-120), agent: "claude", stopped: false, what: "core.git:push-force"
    )

    // MARK: - Goldens

    @Test func watchingSixAgentsReadsAsTheV2Screen() {
        let agents: [HookHost: GuardMode] = [
            .claude: .observe, .codex: .observe, .cursor: .observe,
            .grok: .observe, .pi: .observe, .opencode: .observe,
        ]
        let text = Self.render(StatusInputs(
            version: "0.3.0", service: .running, agents: agents,
            events: [
                Self.watchedPush,
                StatusEvent(time: Self.now.addingTimeInterval(-900), agent: "codex", stopped: false,
                            what: "core.filesystem:rm-rf"),
                StatusEvent(time: Self.now.addingTimeInterval(-1_800), agent: "claude", stopped: false,
                            what: "core.git:reset-hard"),
            ],
            secrets: 2, consoleConnected: true
        ))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines[0] == "◆ rv · ◐ watching 6 agents · 0.3.0")
        #expect(lines[1] == "")
        #expect(lines[2] == "  Today       3 would stop  ·  0 stopped")
        #expect(lines[3] == "  This week   0 stopped  ·  3 would stop")
        // Six agents in one state share one entry: three named, then the rest.
        #expect(lines[4].hasPrefix("  Agents      ") && lines[4].contains(" +3 ◐ watching"), "\(lines[4])")
        #expect(lines[5] == "  Keys        2 locked  ·  console ● connected")
        #expect(lines[7].hasPrefix("    ◐ core.git:push-force  would stop "))
        #expect(lines[7].hasSuffix("claude · 2m ago"))
        #expect(text.hasSuffix("\n> See what rv saw today: rv log\n"))
    }

    @Test func observingAllSaysObservingAndHowToStop() {
        let text = Self.render(StatusInputs(
            version: "0.3.0", service: .running, agents: [.claude: .observe, .codex: .observe],
            events: [Self.watchedPush], secrets: 0, consoleConnected: false, observingAll: true
        ))
        #expect(text.contains("nothing stops · end it: rv observe off"), "\(text)")
        #expect(text.hasPrefix("◆ rv · watching · nothing stops"), "\(text)")
        #expect(text.contains("rv log"), "\(text)")
    }

    @Test func observingAllWithRvdDownSaysCommandsRun() {
        let text = Self.render(StatusInputs(
            version: "0.3.0", service: .down, agents: [.claude: .observe],
            events: [], secrets: 0, consoleConnected: false, observingAll: true
        ))
        #expect(text.contains("rvd is not running"), "\(text)")
        #expect(text.contains("observing, so commands run unchecked"), "\(text)")
    }

    @Test func guardingWithAStopToday() {
        let text = Self.render(StatusInputs(
            version: "0.3.0", service: .running, agents: [.claude: .enforce],
            commandsChecked: 412,
            events: [StatusEvent(time: Self.now.addingTimeInterval(-7_200), agent: "claude", stopped: true,
                                 what: "core.git:reset-hard")],
            secrets: 0, consoleConnected: false
        ))
        // The one look, colour off: the header reads as one line, the
        // bar is two spaces, and a stop today points at its story.
        #expect(text == """
            ◆ rv · ● on · guarding 1 agent · 0.3.0

              Today       412 checked  ·  1 stopped
              This week   1 stopped
              Agents      claude ● guarding
              Keys        0 locked  ·  console not connected

                ✕ core.git:reset-hard                                        claude · 2h ago

            > See why: rv why

            """)
    }

    @Test func mixedModesNameBoth() {
        let text = Self.render(StatusInputs(
            version: "0.3.0", service: .running, agents: [.claude: .enforce, .codex: .enforce, .cursor: .observe],
            events: [], secrets: 1, consoleConnected: false
        ))
        #expect(text.hasPrefix("◆ rv · ● guarding 2 agents · ◐ watching 1 · 0.3.0\n"))
        #expect(text.contains("  This week   nothing stopped this week"))
        #expect(text.hasSuffix("\n> Check every part of rv: rv doctor\n"))
    }

    @Test func rvdDownSaysSoAndNamesTheRestart() {
        let text = Self.render(StatusInputs(
            version: "0.3.0", service: .down, agents: [.claude: .observe],
            events: [Self.watchedPush], secrets: 0, consoleConnected: false
        ))
        #expect(text.hasPrefix("◆ rv · off · ✕ rvd is not running"))
        #expect(text.contains("Agents") == false)
        #expect(text.hasSuffix("\n> rv can't check commands until it runs: rv service restart\n"))
    }

    @Test func notSetUpPointsAtSetup() {
        let text = Self.render(StatusInputs(
            version: "0.3.0", service: .notInstalled, agents: [:], events: [], secrets: 0, consoleConnected: false
        ))
        #expect(text.hasPrefix("◆ rv · off · ○ not set up"))
        #expect(text.hasSuffix("\n> Cover your agents: rv setup\n"))
    }

    @Test func runningWithNoAgentsPointsAtSetup() {
        let text = Self.render(StatusInputs(
            version: "0.3.0", service: .running, agents: [:], events: [], secrets: 0, consoleConnected: false
        ))
        #expect(text.contains("● running, no agents connected"))
        #expect(text.hasSuffix("\n> Connect your agents: rv setup\n"))
    }

    @Test func ledgerOffSaysNothingIsCounted() {
        let text = Self.render(StatusInputs(
            version: "0.3.0", service: .running, agents: [.claude: .observe],
            events: [], eventsRecorded: false, secrets: 0, consoleConnected: false
        ))
        #expect(text.contains("  Today    not counted, rv keeps no log"))
        #expect(text.contains("This week") == false)
    }

    @Test func statusIsFourLinesAndTheNextCommandLast() {
        let text = Self.render(StatusInputs(
            version: "0.3.0", service: .running, agents: [.claude: .observe],
            events: [Self.watchedPush], secrets: 2, consoleConnected: true
        ))
        let lines = text.split(separator: "\n").filter { $0.trimmingCharacters(in: .whitespaces).isEmpty == false }
        // Header, four rows, the card, the next command.
        #expect(lines.count == 7)
        #expect(lines.last?.hasSuffix(": rv log") == true)
    }

    /// The bold look in colour: the ◆ green, the folder beside it, the
    /// stop on a red bar, the week as a sparkline beside its number.
    @Test func colourDrawsTheMarkTheBarAndTheWeek() {
        let colour = Palette(for: ColorCapability(colorsEnabled: true))
        var events = [StatusEvent(time: Self.now.addingTimeInterval(-240), agent: "claude", stopped: true,
                                  what: "rewrites history others pulled")]
        events.append(StatusEvent(time: Self.now.addingTimeInterval(-3 * 86_400), agent: "codex", stopped: true,
                                  what: "core.git:reset-hard"))
        let text = StatusRun.text(StatusInputs(
            version: "0.4.0", service: .running, agents: [.claude: .enforce, .codex: .enforce],
            events: events, secrets: 4, consoleConnected: false, folder: "~/code/app"
        ), now: Self.now, calendar: Self.utc, palette: colour, width: 96)
        let ink = Ink(colour)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines[0].hasPrefix(ink.good("◆") + " " + ink.name("rv") + "  " + ink.detail("~/code/app")))
        #expect(Ink.visibleWidth(lines[0]) == 96)
        #expect(lines.contains { $0.hasPrefix("  " + ink.bad("▌") + " " + ink.bad("✕")) })
        #expect(text.contains(ink.spark([0, 0, 0, 1, 0, 0, 1])))
        #expect(text.contains("2 stopped"))
        #expect(text.contains("\u{1B}[") && lines.last == "")
    }

    /// The week row counts the last seven days and names the busiest one.
    @Test func theWeekCountsSevenDaysAndNamesTheBusiest() {
        let day: TimeInterval = 86_400
        let events = [
            StatusEvent(time: Self.now.addingTimeInterval(-60), agent: "claude", stopped: true, what: "a"),
            StatusEvent(time: Self.now.addingTimeInterval(-2 * day), agent: "claude", stopped: true, what: "b"),
            StatusEvent(time: Self.now.addingTimeInterval(-2 * day - 60), agent: "claude", stopped: false, what: "c"),
            StatusEvent(time: Self.now.addingTimeInterval(-9 * day), agent: "claude", stopped: true, what: "old"),
        ]
        let model = StatusViewModel(StatusInputs(
            version: "0.4.0", service: .running, agents: [.claude: .enforce], events: events,
            secrets: 0, consoleConnected: false
        ), now: Self.now, calendar: Self.utc)
        #expect(model.week == [0, 0, 0, 0, 2, 0, 1])
        #expect(model.stoppedThisWeek == 2)
        #expect(model.wouldStopThisWeek == 1)
        // 1_764_252_000 is a Thursday; two days back is a Tuesday.
        #expect(model.busiestDay == "Tuesday")
        let text = StatusRun.text(StatusInputs(
            version: "0.4.0", service: .running, agents: [.claude: .enforce], events: events,
            secrets: 0, consoleConnected: false
        ), now: Self.now, calendar: Self.utc, palette: colorOffPalette)
        #expect(text.contains("  This week   2 stopped  ·  1 would stop  ·  most on Tuesday\n"))
    }

    @Test func aFolderUnderHomeReadsWithATilde() throws {
        let home = try #require(HomeDirectory(validating: "/Users/chris"))
        #expect(StatusRun.folder("/Users/chris/code/app", home: home) == "~/code/app")
        #expect(StatusRun.folder("/Users/chris", home: home) == "~")
        #expect(StatusRun.folder("/opt/app", home: home) == "/opt/app")
    }

    // MARK: - Counting

    @Test func judgeNotesInShadowAreLeftOut() {
        let model = StatusViewModel(StatusInputs(
            version: "0.3.0", service: .running, agents: [.claude: .observe],
            events: [
                StatusEvent(time: Self.now.addingTimeInterval(-60), agent: "claude", stopped: false,
                            isJudgeNote: true, what: "core.judge:laya-block"),
                Self.watchedPush,
            ],
            secrets: 0, consoleConnected: false
        ), now: Self.now, calendar: Self.utc)
        #expect(model.wouldStopToday == 1)
        #expect(model.last?.what == "core.git:push-force")
    }

    @Test func yesterdayCountsForLastButNotToday() {
        let model = StatusViewModel(StatusInputs(
            version: "0.3.0", service: .running, agents: [.claude: .observe],
            events: [StatusEvent(time: Self.now.addingTimeInterval(-2 * 86_400), agent: "codex", stopped: true,
                                 what: "core.git:reset-hard")],
            secrets: 0, consoleConnected: false
        ), now: Self.now, calendar: Self.utc)
        #expect(model.stoppedToday == 0)
        #expect(model.last?.age == "2d")
        #expect(model.next.command == CommandVocabulary.Command.doctor.invocation)
    }

    @Test(arguments: [(0, "now"), (59, "now"), (60, "1m"), (3_599, "59m"), (3_600, "1h"), (86_400, "1d")])
    func ageIsWholeUnits(seconds: Int, label: String) {
        #expect(StatusViewModel.age(from: Self.now.addingTimeInterval(-Double(seconds)), to: Self.now) == label)
    }

    // MARK: - Gathering

    @Test func gatherReadsTheLedgerSecretsAndAHealthyRvdWithoutCompilingPacks() async throws {
        let home = try isolatedHome()
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let ledger = DenialLedger(configDirectory: configDirectory)
        ledger.append(DenialLedgerRecord(
            timestamp: Self.now.addingTimeInterval(-300), host: .hook(.claude), tool: .file(.read),
            ruleID: RuleID(rawValue: "core.secrets:read")!, category: .secret(.ssh),
            path: "~/.ssh/id_ed25519", observed: true
        ), now: Self.now)
        ledger.append(DenialLedgerRecord(
            timestamp: Self.now.addingTimeInterval(-240), host: .hook(.claude), tool: .bash,
            ruleID: RuleID(rawValue: "core.judge:laya-block")!, category: .pack(.coreJudge),
            path: "", observed: true
        ), now: Self.now)
        let keychain = FakeKeychain()
        let secrets = SecretsEnvironment(
            configDirectory: configDirectory, resolver: keychain.resolver(host: [:]), keychain: keychain.writer)
        _ = try SecretsRun.set(
            name: "OPENAI_API_KEY", value: Data("sk-live-do-not-print".utf8), definition: .environment,
            agents: [], description: nil, environment: secrets).get()

        let sessions = Mutex(0)
        let client = ServiceClient(
            transport: Self.healthyRvd(),
            lazySession: {
                sessions.withLock { $0 += 1 }
                return EvaluateSession()
            },
            allowOnceDirectory: try isolatedAllowOnceDirectory(),
            home: home
        )
        let inputs = await StatusRun.gather(home: home, client: client, environment: [:], now: Self.now)

        #expect(sessions.withLock { $0 } == 0)
        #expect(inputs.service == .running)
        #expect(inputs.secrets == 1)
        #expect(inputs.events.count == 2)
        let text = StatusRun.text(inputs, now: Self.now, calendar: Self.utc, palette: colorOffPalette)
        #expect(text.contains("  Today       1 would stop  ·  0 stopped"))
        #expect(text.contains("    ◐ Read ~/.ssh/id_ed25519  would stop"))
        #expect(text.contains("claude · 5m ago"))
        #expect(text.contains("  Keys        1 locked"))
        #expect(text.contains("sk-live-do-not-print") == false)
        #expect(text.contains("OPENAI_API_KEY") == false)
    }

    @Test func gatherWithNoRvdIsDownOrNotInstalledAndStillQuick() async throws {
        let home = try isolatedHome()
        let sessions = Mutex(0)
        let client = ServiceClient(
            transport: nil,
            lazySession: {
                sessions.withLock { $0 += 1 }
                return EvaluateSession()
            },
            allowOnceDirectory: try isolatedAllowOnceDirectory(),
            home: home
        )
        let inputs = await StatusRun.gather(home: home, client: client, environment: [:], now: Self.now)
        #expect(inputs.service == .notInstalled)
        #expect(sessions.withLock { $0 } == 0)
    }

    /// The decision log counts the whole day (the ledger keeps only 200
    /// rows), and rv doctor's proof rows count nowhere, ledger twin included.
    @Test func todayCountsTheWholeLogAndLeavesOutDoctorProofs() throws {
        let home = try isolatedHome()
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let log = DecisionLog(configDirectory: configDirectory)
        let ledger = DenialLedger(configDirectory: configDirectory)
        let push = RuleID(rawValue: "core.git:push-force")!
        for index in 0..<250 {
            let time = Self.now.addingTimeInterval(-Double(index + 1))
            let id = String(format: "%012x", index + 1)
            log.append(DecisionRecord(
                time: time, verdict: .allowed, host: .hook(.claude), tool: .bash, command: "git push -f",
                id: id, wouldBe: DecisionWouldBe(verdict: .denied, rule: push.rawValue)), now: Self.now, prunes: false)
            ledger.append(DenialLedgerRecord(
                timestamp: time, host: .hook(.claude), tool: .bash, ruleID: push,
                category: .pack(.coreGit), path: "", observed: true, id: id), now: Self.now)
        }
        let probeID = "fffffffffff0"
        let probeTime = Self.now.addingTimeInterval(-0.5)
        log.append(DecisionRecord(
            time: probeTime, verdict: .allowed, host: .hook(.claude), tool: .bash, command: "rm -rf /",
            id: probeID, wouldBe: DecisionWouldBe(verdict: .denied, rule: "core.filesystem:rm-rf-root-home"),
            tag: DecisionRecord.doctorTag), now: Self.now, prunes: false)
        ledger.append(DenialLedgerRecord(
            timestamp: probeTime, host: .hook(.claude), tool: .bash,
            ruleID: RuleID(rawValue: "core.filesystem:rm-rf-root-home")!, category: .pack(.coreFilesystem),
            path: "", observed: true, id: probeID), now: Self.now)

        // An untagged proof call from before doctor skipped it while observing.
        let proofTime = Self.now.addingTimeInterval(-0.25)
        log.append(DecisionRecord(
            time: proofTime, verdict: .allowed, host: .hook(.claude), tool: .bash, command: "rm -rf ~",
            session: HookProof.sessionPrefix + "0f3c", id: "ffffffffffff",
            wouldBe: DecisionWouldBe(verdict: .denied, rule: "core.filesystem:rm-rf-root-home")),
            now: Self.now, prunes: false)
        ledger.append(DenialLedgerRecord(
            timestamp: proofTime, host: .hook(.claude), tool: .bash,
            ruleID: RuleID(rawValue: "core.filesystem:rm-rf-root-home")!, category: .pack(.coreFilesystem),
            path: "", observed: true, session: HookProof.sessionPrefix + "0f3c", id: "ffffffffffff"), now: Self.now)

        let events = StatusRun.todayEvents(
            configDirectory: configDirectory, home: home, now: Self.now, calendar: Self.utc)
        let model = StatusViewModel(StatusInputs(
            version: "0.3.2", service: .running, agents: [.claude: .observe], events: events,
            secrets: 0, consoleConnected: false
        ), now: Self.now, calendar: Self.utc)
        #expect(model.wouldStopToday == 250)
        #expect(model.stoppedToday == 0)
        #expect(events.contains { $0.time == probeTime || $0.time == proofTime } == false)
    }

    @Test func ledgerRowsBecomeEventsWithoutArgv() {
        let bash = StatusRun.event(DenialLedgerRecord(
            timestamp: Self.now, host: .hook(.codex), tool: .bash, ruleID: RuleID(rawValue: "core.git:reset-hard")!,
            category: .pack(.coreGit), path: ""
        ))
        // The stop card's harm, not the rule id (N15); still never argv.
        #expect(bash == StatusEvent(
            time: Self.now, agent: "codex", stopped: true, what: "throws away changes you haven't committed"))
        let judge = StatusRun.event(DenialLedgerRecord(
            timestamp: Self.now, host: .hook(.claude), tool: .bash, ruleID: RuleID(rawValue: "core.judge:laya-block")!,
            category: .pack(.coreJudge), path: "", observed: true
        ))
        #expect(judge.isJudgeNote)
    }

    @Test func anOrganizationPinShowsGuardingWhateverTheConfigSays() {
        let watching = GuardConfig(mode: .observe)
        #expect(StatusRun.mode(watching, host: .claude, pinnedByOrganization: true) == .enforce)
        #expect(StatusRun.mode(watching, host: .claude, pinnedByOrganization: false) == .observe)
    }

    @Test(arguments: [
        ([DoctorCheck(id: .packs, status: .ok, message: "ready")], true),
        ([DoctorCheck(id: .packs, status: .error, message: "broken")], false),
        ([], false),
    ])
    func rvdsPackCheckIsReadyOnlyWhenItSaysOk(checks: [DoctorCheck], ready: Bool) async throws {
        let home = try isolatedHome()
        let client = ServiceClient(
            transport: ScriptedTransport(
                ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: ProtocolVersion.serviceSemver, status: .ok),
                responseResult: .doctorSnapshot(DoctorSnapshotReply(
                    state: .running, idleExitSeconds: 300, packsEnabled: dayOnePackIDs, checks: checks))
            ),
            lazySession: { EvaluateSession() },
            allowOnceDirectory: try isolatedAllowOnceDirectory(),
            home: home
        )
        guard case .xpc(_, let localReady) = await client.diagnostics(checkingLocalPacks: false) else {
            Issue.record("expected rvd's snapshot")
            return
        }
        #expect(localReady == ready)
    }

    static func healthyRvd() -> ScriptedTransport {
        ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: ProtocolVersion.serviceSemver, status: .ok),
            responseResult: .doctorSnapshot(DoctorSnapshotReply(
                state: .running, idleExitSeconds: 300, packsEnabled: dayOnePackIDs,
                checks: [DoctorCheck(id: .packs, status: .ok, message: "ready")]
            ))
        )
    }
}
