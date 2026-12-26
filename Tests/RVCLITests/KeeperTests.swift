#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVPolicy
import RVPresentation
import RVService
import RVTheme
import Testing
@testable import RVCLI

/// rv's keeper (`rv doctor --heal`): only the page's "Heals itself" rows,
/// each restoring protection; everything else waits for the person.
struct KeeperPlanTests {
    static func model(
        service: DoctorServiceState = .running, hosts: [DoctorHostView] = [DoctorHostView(host: .claude, state: .wired)]
    ) -> DoctorViewModel {
        DoctorViewModel(
            service: DoctorServiceView(
                state: service, protocolName: "rv.ipc.v1", serviceSemver: "1.0.0", label: "dev.rv.evaluate",
                fallback: .ready, launchAgent: .loaded),
            packs: DoctorPacksView(enabled: dayOnePackIDs, registry: .ready), hosts: hosts, config: .readable)
    }

    static func helper(_ pid: Int32, attached: Bool?) -> DoctorBoxHelper {
        DoctorBoxHelper(facts: BoxHelperFacts(
            pid: pid, startSeconds: 1, executablePath: "/usr/local/lib/rv/rv-workspace-host",
            replacedSinceLaunch: true, signatureInvalid: true, otherInstall: false, attached: attached))
    }

    static let repin = DoctorRepin(team: "T", teamName: nil, binaries: [], manifest: "", previousSHA256: "")

    /// One check of every tier, with every action doctor knows.
    static let everyCheck: [DoctorMoreCheck] = [
        DoctorMoreCheck(id: "trust-pin", row: .boxes, severity: .fail, what: "This Mac trusts a different rv build",
                        detail: "d", tier: .password, action: .repin(repin)),
        DoctorMoreCheck(id: "approvals-unavailable", row: .boxes, severity: .fail, what: "RVApprovals isn't running",
                        detail: "d", tier: .oneYes, action: .reloadCustodian),
        DoctorMoreCheck(id: "microvm-disk", row: .boxes, severity: .fail, what: "This Mac is low on disk for a box",
                        detail: "d", tier: .oneYes, action: .tidyImageFiles(count: 3)),
        DoctorMoreCheck(id: "agent-image", row: .boxes, severity: .fail, what: "The agent image for this rv isn't on this Mac",
                        detail: "d", tier: .oneYes, action: .prepareAgentImage(reference: "r", version: "1")),
        DoctorMoreCheck(id: "path-order", row: .agents, severity: .fail, what: "Another rv comes first on PATH",
                        detail: "d", tier: .you),
        DoctorMoreCheck(id: "opencode-plugin", row: .agents, severity: .fail, what: "OpenCode 2 can't load rv's plugin",
                        detail: "d", tier: .info),
        DoctorMoreCheck(id: "judge-pool", row: .rules, severity: .warn, what: "Judge is on but not answering",
                        detail: "d", tier: .oneYes, action: .restartJudge),
    ]

    @Test func onlyRestartingTheJudgePoolIsAHealAmongTheChecksActions() {
        let actions: [DoctorCheckAction] = [
            .repin(Self.repin), .reloadCustodian, .tidyImageFiles(count: 1),
            .prepareAgentImage(reference: "r", version: "1"), .restartJudge,
        ]
        for tier in [DoctorFixTier.oneYes, .password, .you, .info] {
            for action in actions {
                let allowed = KeeperPlan.mayHeal(action, tier: tier)
                #expect(allowed == (tier == .oneYes && action == .restartJudge), "\(action) at \(tier)")
            }
        }
    }

    @Test func everyNonHealTierWaitsOnThePerson() {
        var model = Self.model()
        model.checks = Self.everyCheck
        let items = KeeperPlan.items(model, remembered: [])
        #expect(items.compactMap(\.heal) == [.restartJudge])
        let needs = Set(items.filter { $0.heal == nil }.map(\.check))
        #expect(needs == ["trust-pin", "approvals-unavailable", "microvm-disk", "agent-image", "path-order", "opencode-plugin"])
    }

    @Test func aJudgeCheckAtAnotherTierIsNotHealed() {
        var model = Self.model()
        model.checks = [DoctorMoreCheck(id: "judge-pool", row: .rules, severity: .fail, what: "Judge is on but not answering",
                                        detail: "d", tier: .you, action: .restartJudge)]
        #expect(KeeperPlan.items(model, remembered: []).allSatisfy { $0.heal == nil })
    }

    @Test func helpersWithABoxOpenAreNeverTouched() {
        var model = Self.model()
        model.boxHelpers = .checked(
            [Self.helper(1, attached: false), Self.helper(2, attached: true), Self.helper(3, attached: nil)], unreadable: 0)
        let items = KeeperPlan.items(model, remembered: [])
        let stopped = items.compactMap { item -> [Int32]? in
            if case .stopHelpers(let helpers) = item.heal { return helpers.map(\.pid) }
            return nil
        }
        #expect(stopped == [[1]])
        #expect(items.contains { $0.check == "box-helper-open" && $0.heal == nil })
    }

    @Test func runsThatNeverCameHomeAreLeftAlone() {
        var model = Self.model()
        model.leftovers = .summary(DoctorLeftoversSummary(sessions: 2, strandedImages: 1, unattachedImageFiles: 4))
        #expect(KeeperPlan.items(model, remembered: []).isEmpty)
    }

    /// 19 Dec: a box VM an earlier rv left on (no helper) is the keeper's
    /// to turn off; one beside a live helper is not.
    @Test func aBoxVMLeftOnIsTurnedOff() {
        var model = Self.model()
        model.boxHelpers = .checked([DoctorBoxHelper(facts: Self.helper(5, attached: true).facts, place: "qa-pi-1")], unreadable: 0)
        model.vmsOn = [
            DoctorVMOn(place: "rv-qa-box-pi", path: "~/rv-qa-box-pi", memoryMiB: 2048, pid: 30892, workspace: "/Users/c/rv-qa-box-pi", empty: true),
            DoctorVMOn(place: "qa-pi-1", path: "~/qa-pi-1", memoryMiB: 2048, pid: 40, workspace: "/Users/c/qa-pi-1", empty: true),
        ]
        model.leftovers = .summary(DoctorLeftoversSummary(sessions: 0, strandedImages: 0, unattachedImageFiles: 0))
        let items = KeeperPlan.items(model, remembered: [])
        #expect(items.compactMap(\.heal) == [.stopVMs([model.vmsOn[0]])])
        #expect(KeeperHeal.stopVMs([model.vmsOn[0]]).healedWords == "Turned off 1 box VM · files kept")
        // A helper rv couldn't read might be that box's: nothing is turned off.
        var unsure = model
        unsure.boxHelpers = .checked(model.boxHelpers?.helpers ?? [], unreadable: 1)
        #expect(KeeperPlan.items(unsure, remembered: []).contains { $0.heal != nil } == false)
        unsure.boxHelpers = .unknown("no list")
        #expect(KeeperPlan.items(unsure, remembered: []).contains { $0.heal != nil } == false)
        // A run that never finished owns its VM.
        var run = model
        run.leftovers = .summary(DoctorLeftoversSummary(
            sessions: 1, strandedImages: 0, unattachedImageFiles: 0,
            unfinished: [DoctorUnfinishedRun(place: "rv-qa-box-pi", path: "~/rv-qa-box-pi")]))
        #expect(KeeperPlan.items(run, remembered: []).contains { $0.heal != nil } == false)
    }

    @Test("what rv's own tests left goes to the trash by itself, in safe words")
    func testLeftovers() {
        let model = Self.model()
        let items = KeeperPlan.items(model, remembered: [], testLeftovers: 2)
        #expect(items.map(\.heal) == [.clearTestLeftovers(count: 2)])
        #expect(items.allSatisfy { DoctorHistoryEvent.wordsAreSafe($0.words) && DoctorHistoryEvent.checkIsSafe($0.check) })
        #expect(DoctorHistoryEvent.wordsAreSafe(KeeperHeal.clearTestLeftovers(count: 2).healedWords))
    }

    @Test func aVolumeBoxRecoveryRestoresIsLeftToIt() {
        let items = KeeperPlan.items(Self.model(), remembered: [], stranded: [
            KeeperStrandedVolume(device: "/dev/disk9", restoresOnStart: true),
        ])
        #expect(items.count == 1 && items[0].heal == nil)
        let detach = KeeperPlan.items(Self.model(), remembered: [], stranded: [
            KeeperStrandedVolume(device: "/dev/disk9", restoresOnStart: false),
        ])
        #expect(detach[0].heal == .detachVolume(device: "/dev/disk9"))
    }

    @Test func hooksComeBackOnlyForAgentsRvWiredAndNeverOverAnotherTool() {
        let model = Self.model(hosts: [
            DoctorHostView(host: .claude, state: .absentFile), DoctorHostView(host: .codex, state: .absentFile),
            DoctorHostView(host: .cursor, state: .occupied), DoctorHostView(host: .grok, state: .broken),
            DoctorHostView(host: .pi, state: .absentFile),
        ])
        let items = KeeperPlan.items(model, remembered: [.claude, .cursor, .pi], offHosts: [.pi])
        #expect(items.compactMap(\.heal) == [.rewireHook(.claude), .rewireHook(.grok)])
        #expect(items.contains { $0.check == "hook-taken-cursor" && $0.heal == nil })
        #expect(items.contains { $0.check.hasSuffix("codex") } == false, "rv never wired Codex")
        #expect(items.contains { $0.check.hasSuffix("-pi") } == false, "the person turned rv off for Pi")
    }

    @Test func aDownRvdIsRestartedOnceAndAHookThatFailsItsProofWaits() {
        var model = Self.model(service: .down)
        model.speed = DoctorSpeedView(timing: nil, recentMiss: true)
        model.proofs = [HookProofResult(host: .claude, outcome: .answeredAllow, milliseconds: 4)]
        let items = KeeperPlan.items(model, remembered: [.claude])
        #expect(items.compactMap(\.heal) == [.restartRvd])
        #expect(items.contains { $0.check == "hook-proof-claude" && $0.heal == nil })
        var missed = Self.model()
        missed.speed = DoctorSpeedView(timing: DoctorSpeedTiming(answeredMs: [9, 9], sent: 2), recentMiss: true)
        #expect(KeeperPlan.items(missed, remembered: []).isEmpty, "a stop an hour ago alone doesn't restart a fast rvd")
        var slow = Self.model()
        slow.speed = DoctorSpeedView(timing: DoctorSpeedTiming(answeredMs: [900, 900], sent: 3), recentMiss: true)
        #expect(KeeperPlan.items(slow, remembered: []).compactMap(\.heal) == [.speed(.restart)])
    }

    @Test func doctorWordsWithAPathBecomePlainWords() {
        var model = Self.model()
        model.problems = [DoctorProblem(id: "peer-trust-role-unsatisfied-workspaceHost", severity: .fail,
                                        summary: "/Users/c/.local/bin/rvd is not trusted", fix: "x")]
        let item = KeeperPlan.items(model, remembered: [])[0]
        #expect(item.check == "peer-trust-role-unsatisfied-workspacehost")
        #expect(DoctorHistoryEvent.wordsAreSafe(item.words))
        #expect(item.words.contains("/") == false)
    }

    @Test func theBudgetSkipsHealsThatCannotFinish() async {
        let items = [
            KeeperItem(check: "rvd-down", words: "rvd stopped answering", heal: .restartRvd),
            KeeperItem(check: "judge-pool", words: "Judge wasn't answering", heal: .restartJudge),
            KeeperItem(check: "trust-pin", words: "w", heal: nil),
        ]
        var left: [Duration] = [.seconds(10), .seconds(1)]
        let actions = KeeperActions(
            restartRvd: { .healed }, speed: { _ in .healed }, rewire: { _ in .healed }, stopHelpers: { _ in .healed },
            restartJudge: { Issue.record("past the budget"); return .healed }, detachVolume: { _ in .healed })
        let results = await KeeperRun.apply(items, actions: actions, timeLeft: { left.removeFirst() })
        #expect(results.map(\.1) == [.healed, .skipped, nil])
    }
}

/// The history the keeper writes, and the notification de-dup it drives.
struct KeeperHistoryTests {
    static let now: Int64 = 1_800_000_000
    static let sameDay: @Sendable (Int64, Int64) -> Bool = { $0 / 86_400 == $1 / 86_400 }
    static let lost = KeeperItem(check: "hook-lost-claude", words: "Claude Code lost rv's hook", heal: .rewireHook(.claude))
    static let pin = KeeperItem(check: "trust-pin", words: "This Mac trusts a different rv build", heal: nil)

    @Test func aHealWritesBrokeThenHealed() {
        let events = KeeperHistory.events([(Self.lost, .healed)], history: [], now: Self.now, sameDay: Self.sameDay)
        #expect(events.map(\.kind) == [.broke, .healed])
        #expect(events[1].words == "Put Claude Code's hook back · proved")
    }

    @Test func aFailedHealWaitsOnThePersonWithWhy() {
        let events = KeeperHistory.events(
            [(Self.lost, .failed("put back, but it didn't pass the proof"))], history: [], now: Self.now, sameDay: Self.sameDay)
        #expect(events.map(\.kind) == [.needsYou])
        #expect(events[0].words == "Claude Code lost rv's hook · put back, but it didn't pass the proof")
        #expect(KeeperHistory.events([(Self.lost, .skipped)], history: [], now: Self.now, sameDay: Self.sameDay).isEmpty)
    }

    @Test func aNeedIsAskedAtMostOncePerDay() {
        let first = KeeperHistory.events([(Self.pin, nil)], history: [], now: Self.now, sameDay: Self.sameDay)
        #expect(first.map(\.kind) == [.needsYou])
        let hourLater = KeeperHistory.events([(Self.pin, nil)], history: first, now: Self.now + 3600, sameDay: Self.sameDay)
        #expect(hourLater.isEmpty, "no second notification the same day")
        let nextDay = KeeperHistory.events([(Self.pin, nil)], history: first, now: Self.now + 86_400, sameDay: Self.sameDay)
        #expect(nextDay.map(\.kind) == [.needsYou])
    }

    @Test func aHealNeverNotifies() {
        let events = KeeperHistory.events([(Self.lost, .healed)], history: [], now: Self.now, sameDay: Self.sameDay)
        #expect(events.contains { $0.kind == .needsYou } == false)
    }

    @Test func aWaitThatIsGoneIsClosed() {
        let first = KeeperHistory.events([(Self.pin, nil)], history: [], now: Self.now, sameDay: Self.sameDay)
        let later = KeeperHistory.events([], history: first, now: Self.now + 60, sameDay: Self.sameDay)
        #expect(later.map(\.kind) == [.fixedByYou])
        #expect(later[0].check == "trust-pin")
    }

    @Test func doctorsYesRecordsFixedByYou() {
        let helpers = KeeperItem(check: "box-helper-old", words: "Boxes couldn't open", heal: .stopHelpers([
            KeeperPlanTests.helper(1, attached: false), KeeperPlanTests.helper(2, attached: false),
        ]))
        let events = KeeperHistory.fixedByYou(before: [helpers, Self.pin], after: [Self.pin], history: [], now: Self.now)
        #expect(events.map(\.kind) == [.broke, .fixedByYou])
        #expect(events[1].words == "rv doctor stopped 2 old box helpers")
    }

    @Test func theNotificationIsEscapedForAppleScript() {
        let asks = [DoctorHistoryEvent(at: 1, kind: .needsYou, check: "x", words: #"A "quoted" \ thing · why"#)]
        #expect(KeeperNotifier.message(asks) == #"rv needs you: A "quoted" \ thing. Run rv doctor."#)
        #expect(KeeperNotifier.script("a\"b\\c\nd") == #"display notification "a\"b\\c d" with title "rv""#)
        #expect(KeeperNotifier.message(asks + asks) == "rv needs you: 2 things. Run rv doctor.")
    }
}

/// The lock, rvd's health log, the launch agent and bare `rv`'s line.
struct KeeperRunTests {
    static func tempHome() throws -> (HomeDirectory, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-keeper-\(UUID().uuidString)")
        let config = root.appendingPathComponent(".config/rv", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        guard let home = HomeDirectory(validating: root.path) else { throw CocoaError(.fileNoSuchFile) }
        return (home, config)
    }

    @Test func onlyOneKeeperRunsAtATime() throws {
        let (_, config) = try Self.tempHome()
        let first = try #require(KeeperLock.acquire(configDirectory: config))
        #expect(KeeperLock.acquire(configDirectory: config) == nil)
        first.release()
        let again = try #require(KeeperLock.acquire(configDirectory: config))
        again.release()
        var info = stat()
        #expect(stat(config.appendingPathComponent(KeeperLock.fileName).path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
    }

    @Test func theLockIsNeverASymlink() throws {
        let (_, config) = try Self.tempHome()
        let target = config.appendingPathComponent("target")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(
            atPath: config.appendingPathComponent(KeeperLock.fileName).path, withDestinationPath: target.path)
        #expect(KeeperLock.acquire(configDirectory: config) == nil)
    }

    @Test func anAgentGetsNoHeals() async {
        let code = await KeeperRun.run(environment: ["HOME": "/nonexistent", "CLAUDECODE": "1"])
        #expect(code == 2)
    }

    @Test func rvdsHealthLogIsReadTolerantly() {
        let text = """
            {"event":"stall","at":1800000000,"seconds":6}
            not json
            {"kind":"restart","ts":"2027-01-15T08:00:05Z"}
            {"type":"start","at":1800000100}
            {"event":"restart","at":1800009999}
            """
        let events = DoctorHealthLog.events(text, now: 1_800_010_000)
        #expect(events == [
            DoctorHistoryEvent(at: 1_800_000_000, kind: .broke, check: "rvd-stall", words: "rvd stopped answering · for 6s"),
            DoctorHistoryEvent(at: 1_800_000_005, kind: .healed, check: "rvd-stall", words: "Restarted rvd"),
        ])
        #expect(DoctorHealthLog.events("", now: 1).isEmpty)
    }

    /// Each hang ends where rvd was back: its own restart, a later start,
    /// or answering calls again. Two hangs never read as one.
    @Test func aHangEndsWhenRvdIsBackHoweverItCameBack() {
        func healing(_ lines: String...) -> [String] {
            DoctorHealthLog.events(lines.joined(separator: "\n"), now: 1_800_010_000)
                .filter { $0.kind != .broke }.map { "\($0.kind.rawValue) \($0.words) \($0.at)" }
        }
        let stall = #"{"event":"stall","at":1800000000,"seconds":6}"#
        let healed = DoctorHistoryKind.healed.rawValue, you = DoctorHistoryKind.fixedByYou.rawValue
        #expect(healing(stall, #"{"event":"start","at":1800000030}"#) == ["\(healed) Restarted rvd 1800000030"])
        #expect(healing(stall, #"{"event":"serving","at":1800000031}"#) == ["\(healed) Restarted rvd 1800000031"])
        #expect(healing(stall, #"{"event":"start","at":1800005000}"#) == ["\(you) Restarted rvd 1800005000"])
        #expect(healing(#"{"event":"calls","at":1799999940,"calls":4}"#, stall, #"{"event":"calls","at":1800000060,"calls":2}"#)
            == ["\(healed) rvd answered again 1800000060"])
        #expect(healing(stall).isEmpty)
        let two = DoctorHealthLog.events(
            [stall, #"{"event":"calls","at":1800000060,"calls":2}"#, #"{"event":"stall","at":1800003000}"#]
                .joined(separator: "\n"), now: 1_800_010_000)
        #expect(two.map(\.kind) == [.broke, .healed, .broke])
    }

    /// The log holds a week in two files; a hang is found in either, however
    /// far from the end of it.
    @Test func theWholeHealthLogIsRead() throws {
        let (home, _) = try Self.tempHome()
        let log = DoctorHistoryRun.healthLog(home: home.rawValue)
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let now = Int64(Date().timeIntervalSince1970)
        let call = #"{"event":"calls","at":\#(now - 100),"calls":1}"# + "\n"
        let filler = String(repeating: call, count: 400 * 1024 / call.utf8.count)
        try Data("{\"event\":\"stall\",\"at\":\(now - 5000)}\n{\"event\":\"start\",\"at\":\(now - 4990)}\n".utf8).write(to: URL(fileURLWithPath: log.path + ".1"))
        try Data(("{\"event\":\"stall\",\"at\":\(now - 3000)}\n" + filler).utf8).write(to: log)
        for path in [log.path, log.path + ".1"] {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
        let broke = DoctorHealthLog.events(DoctorHistoryRun.healthText(home: home.rawValue), now: now)
            .filter { $0.kind == .broke }.map(\.at)
        #expect(broke == [now - 5000, now - 3000])
    }

    @Test func bareRvSaysWhatHappenedSinceTheLastLookOnce() throws {
        let (home, config) = try Self.tempHome()
        let now = Int64(Date().timeIntervalSince1970)
        DoctorHistoryLog.markSeen(configDirectory: config, now: now - 600)
        #expect(DoctorHistoryLog.append([
            DoctorHistoryEvent(at: now - 60, kind: .broke, check: "hook-lost-claude",
                               words: "Claude Code lost rv's hook · its settings file was rewritten"),
            DoctorHistoryEvent(at: now - 60, kind: .healed, check: "hook-lost-claude", words: "Put Claude Code's hook back · proved"),
        ], configDirectory: config, now: now))
        let lines = DoctorHistoryRun.sinceBlock(home: home, now: now, palette: colorOffPalette)
        #expect(lines.first == "Since you last looked:")
        #expect(lines.contains { $0.hasPrefix("  ✓ Put Claude Code's hook back at ") && $0.hasSuffix("· its settings file was rewritten · proved") })
        #expect(lines.last == "> What happened: rv doctor history")
        #expect(DoctorHistoryRun.sinceBlock(home: home, now: now + 1, palette: colorOffPalette).isEmpty)
    }

    @Test func theLaunchAgentWatchesWiredAgentsSettingsHourly() throws {
        let (home, _) = try Self.tempHome()
        let layout = OwnedPaths(home: home)
        let watch = SetupRun.keeperWatchPaths(layout: layout, hosts: [.claude, .codex])
        #expect(watch.contains(home.rawValue + "/.claude/settings.json"))
        #expect(watch.contains(layout.codexHooksJSON))
        let plist = SetupRun.keeperPlist(rvPath: "/u/a&b/rv", home: home.rawValue, watchPaths: watch)
        let keys = try #require(
            PropertyListSerialization.propertyList(from: Data(plist.utf8), format: nil) as? [String: Any])
        #expect(keys["Label"] as? String == "dev.rv.keeper")
        #expect(keys["ProgramArguments"] as? [String] == ["/u/a&b/rv", "doctor", "--heal"])
        #expect(keys["WatchPaths"] as? [String] == watch)
        #expect(keys["StartInterval"] as? Int == 3600)
        #expect(keys["ThrottleInterval"] as? Int == 10)
    }

    @Test func linuxGetsAPathAndATimerUnit() throws {
        let units = try #require(SetupRun.keeperUnits(rvPath: "/home/u/.local/bin/rv", watchPaths: ["/home/u/100%/s.json"]))
        #expect(units.map(\.name) == ["dev.rv.keeper.service", "dev.rv.keeper.timer", "dev.rv.keeper.path"])
        #expect(units[0].body.contains(#"ExecStart="/home/u/.local/bin/rv" doctor --heal"#))
        #expect(units[1].body.contains("OnUnitActiveSec=3600s"))
        #expect(units[2].body.contains("PathChanged=/home/u/100%%/s.json"))
        #expect(SetupRun.keeperUnits(rvPath: "/a\nb", watchPaths: []) == nil)
        #expect(SetupRun.keeperUnits(rvPath: "/a", watchPaths: [])?.count == 2)
    }
}
