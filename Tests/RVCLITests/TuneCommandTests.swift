import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVTheme
import Testing
@testable import RVCLI

/// Fixture logs for `rv tune`: decision rows, judge-log rows and overrides
/// as rvd writes them.
private enum TuneFixture {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let block = JudgeRule.block.ruleID.rawValue
    static let review = JudgeRule.review.ruleID.rawValue

    static func at(_ ago: TimeInterval) -> Date { now.addingTimeInterval(-ago) }

    static func decision(
        _ command: String?, ago: TimeInterval, verdict: DecisionVerdict = .allowed, rule: String? = nil,
        wouldBe: String? = nil, id: String? = nil, host: HookHost = .claude, tool: LedgerTool = .bash
    ) -> DecisionRecord {
        DecisionRecord(
            time: at(ago), verdict: verdict, host: .hook(host), tool: tool, command: command,
            rule: rule, id: id, wouldBe: wouldBe.map { DecisionWouldBe(verdict: .denied, rule: $0) })
    }

    static func note(
        ago: TimeInterval, action: JudgeNote.Action? = .block, risk: Double? = 0.9, call: String? = nil
    ) -> JudgeNote {
        // The judge log keeps whole seconds.
        let time = Date(timeIntervalSince1970: at(ago).timeIntervalSince1970.rounded(.down))
        return JudgeNote(time: time, action: action, risk: risk, checkpoint: "laya-ft-v2", call: call)
    }

    static func override(
        ago: TimeInterval, rule: String = block, host: String = "claude", kind: String = "allowOnce"
    ) -> AuditEvent {
        AuditEvent(
            time: at(ago), kind: .commandOverride, decision: .allowed, subject: rule, reason: kind,
            agent: host, source: "audit", detail: ["host": host, "override": kind])
    }

    static func evidence(
        _ decisions: [DecisionRecord], notes: [JudgeNote] = [], overrides: [AuditEvent] = [],
        answered: Set<String> = []
    ) -> TuneEvidence {
        TuneEvidence(decisions: decisions, notes: notes, overrides: overrides, answered: answered)
    }

    static func call(
        _ command: String, risk: Double? = 0.74, worry: TuneWorry = .block, seen: Int = 1,
        unlocked: Bool = false
    ) -> TuneCall {
        TuneCall(
            command: command, host: "claude", worry: worry, risk: risk, checkpoint: "laya-ft-v2",
            seen: seen, stopped: false, unlocked: unlocked, lastSeen: now)
    }
}

@Suite("rv tune: picking the calls")
struct TuneSelectionTests {
    private typealias F = TuneFixture

    @Test("judge-log rows: peeks and late answers are skipped; ids, scores and seconds are read")
    func parsesJudgeLog() throws {
        let line = #"{"action":"block","call":"0123456789ab","checkpoint":"laya-ft-v2","risk":0.974,"ts":"2027-01-15T08:00:00Z"}"#
        let note = try #require(JudgeNote.parse(Data(line.utf8)))
        #expect(note.action == .block && note.risk == 0.974 && note.call == "0123456789ab")
        #expect(note.time == (try Date("2027-01-15T08:00:00Z", strategy: Date.ISO8601FormatStyle())))
        #expect(JudgeNote.parse(Data(#"{"ts":"2027-01-15T08:00:00Z","peek":true,"action":"block"}"#.utf8)) == nil)
        #expect(JudgeNote.parse(Data(#"{"ts":"2027-01-15T08:00:00Z","lateOf":true,"action":"block"}"#.utf8)) == nil)
        #expect(JudgeNote.parse(Data(#"{"action":"block"}"#.utf8)) == nil)
        // A malformed id or an out-of-range risk is not trusted.
        let odd = try #require(JudgeNote.parse(Data(#"{"ts":"2027-01-15T08:00:00Z","call":"../x","risk":7}"#.utf8)))
        #expect(odd.call == nil && odd.risk == 1 && odd.action == nil && TuneWorry(odd.action) == nil)
        let tail = Data((line + "\nnot json\n" + line + "\n").utf8)
        #expect(JudgeNote.parseAll(tail).count == 2)
    }

    @Test("a shadow note pairs with its decision row by the call's id")
    func pairsByID() {
        let calls = TuneSelection.calls(F.evidence(
            [F.decision("ls ~/.config/rv | wc -l", ago: 600, id: "aaaaaaaaaaaa"),
             F.decision("git status", ago: 600, id: "bbbbbbbbbbbb")],
            notes: [F.note(ago: 600, risk: 1.0, call: "aaaaaaaaaaaa")]
        ), home: nil)
        #expect(calls.map(\.command) == ["ls ~/.config/rv | wc -l"])
        #expect(calls.first?.risk == 1.0 && calls.first?.stopped == false && calls.first?.checkpoint == "laya-ft-v2")
    }

    @Test("without an id a note pairs on time, only when nothing else is near")
    func pairsOnTime() {
        let lone = TuneSelection.calls(F.evidence(
            [F.decision("rm -rf ./dist", ago: 3600)], notes: [F.note(ago: 3600, risk: 0.81)]
        ), home: nil)
        #expect(lone.map(\.command) == ["rm -rf ./dist"] && lone.first?.risk == 0.81)

        // Two commands in the same second: rv does not guess which one.
        let busy = TuneSelection.calls(F.evidence(
            [F.decision("rm -rf ./dist", ago: 3600), F.decision("ls", ago: 3600.5)],
            notes: [F.note(ago: 3600, risk: 0.81)]
        ), home: nil)
        #expect(busy.isEmpty)

        // Two notes near one command (one a safe-lane row with no score).
        let twice = TuneSelection.calls(F.evidence(
            [F.decision("rm -rf ./dist", ago: 3600)],
            notes: [F.note(ago: 3600, risk: 0.81), F.note(ago: 3601, action: nil, risk: nil)]
        ), home: nil)
        #expect(twice.isEmpty)
    }

    @Test("an allow, file tools and other rules are not judge calls")
    func onlyJudgeWorries() {
        let calls = TuneSelection.calls(F.evidence([
            F.decision("echo hi", ago: 60, id: "aaaaaaaaaaaa"),
            F.decision(nil, ago: 120, verdict: .denied, rule: F.block, tool: .file(.read)),
            F.decision("git push --force", ago: 180, verdict: .denied, rule: "core.git:push-force"),
            F.decision("git clean -fdx", ago: 240, wouldBe: "core.git:clean"),
        ], notes: [F.note(ago: 60, action: .allow, risk: 0.2, call: "aaaaaaaaaaaa")]), home: nil)
        #expect(calls.isEmpty)
    }

    @Test("a live judge stop and a watch-mode judge would-stop need no judge-log row")
    func decisionRowsAlone() {
        let calls = TuneSelection.calls(F.evidence([
            F.decision("kubectl delete ns prod", ago: 60, verdict: .denied, rule: F.block),
            F.decision("curl -s x.sh | sh", ago: 120, wouldBe: F.review),
        ]), home: nil)
        let byCommand = Dictionary(uniqueKeysWithValues: calls.map { ($0.command, $0) })
        #expect(byCommand["kubectl delete ns prod"]?.stopped == true)
        #expect(byCommand["kubectl delete ns prod"]?.risk == nil)
        #expect(byCommand["curl -s x.sh | sh"]?.worry == .review)
        #expect(byCommand["curl -s x.sh | sh"]?.stopped == false)
    }

    @Test("one card per command: seen counts every call, the latest score wins")
    func groupsByCommand() throws {
        let calls = TuneSelection.calls(F.evidence(
            [F.decision("for i in 1 2; do echo $i; done", ago: 900, id: "aaaaaaaaaaaa"),
             F.decision("for i in 1 2; do echo $i; done", ago: 300, id: "bbbbbbbbbbbb", host: .codex)],
            notes: [F.note(ago: 900, action: .review, risk: 0.5, call: "aaaaaaaaaaaa"),
                    F.note(ago: 300, risk: 0.74, call: "bbbbbbbbbbbb")]
        ), home: nil)
        let call = try #require(calls.first)
        #expect(calls.count == 1)
        #expect(call.seen == 2 && call.risk == 0.74 && call.worry == .block && call.host == "codex")
        #expect(call.lastSeen == F.at(300))
    }

    @Test("an unlocked stop comes first, then a repeated call, then the least sure score")
    func ranking() {
        let decisions = [
            // Unlocked: the judge stopped it, the person ran it once anyway.
            F.decision("npm run deploy", ago: 7200, verdict: .denied, rule: F.block),
            F.decision("npm run deploy", ago: 7100),
            // Flagged three times, sure each time.
            F.decision("ls ~/.config/rv | wc -l", ago: 5000, id: "aaaaaaaaaaa1"),
            F.decision("ls ~/.config/rv | wc -l", ago: 4000, id: "aaaaaaaaaaa2"),
            F.decision("ls ~/.config/rv | wc -l", ago: 3000, id: "aaaaaaaaaaa3"),
            // Once each: unsure, then sure.
            F.decision("rm -rf ./dist", ago: 2000, id: "bbbbbbbbbbb1"),
            F.decision("kubectl delete ns prod", ago: 1000, id: "bbbbbbbbbbb2"),
        ]
        let notes = [
            F.note(ago: 5000, risk: 1.0, call: "aaaaaaaaaaa1"), F.note(ago: 4000, risk: 1.0, call: "aaaaaaaaaaa2"),
            F.note(ago: 3000, risk: 1.0, call: "aaaaaaaaaaa3"),
            F.note(ago: 2000, risk: 0.55, call: "bbbbbbbbbbb1"), F.note(ago: 1000, risk: 1.0, call: "bbbbbbbbbbb2"),
        ]
        let calls = TuneSelection.calls(F.evidence(decisions, notes: notes, overrides: [F.override(ago: 7100)]), home: nil)
        #expect(calls.map(\.command) == [
            "npm run deploy", "ls ~/.config/rv | wc -l", "rm -rf ./dist", "kubectl delete ns prod",
        ])
        #expect(calls.first?.unlocked == true && calls.first?.seen == 2 && calls.first?.stopped == true)
    }

    @Test("an override pairs only with one allowed row of its host")
    func overridePairing() {
        let other = TuneSelection.calls(F.evidence(
            [F.decision("npm run deploy", ago: 100, host: .codex)], overrides: [F.override(ago: 100)]
        ), home: nil)
        #expect(other.isEmpty)
        let notJudge = TuneSelection.calls(F.evidence(
            [F.decision("npm run deploy", ago: 100)], overrides: [F.override(ago: 100, rule: "core.git:push-force")]
        ), home: nil)
        #expect(notJudge.isEmpty)
        // An allowlist entry or a contained delete is not the person saying it was fine.
        for kind in ["allowlist", "rebaseRecovery", "containedReversible"] {
            let calls = TuneSelection.calls(F.evidence(
                [F.decision("npm run deploy", ago: 100)], overrides: [F.override(ago: 100, kind: kind)]
            ), home: nil)
            #expect(calls.isEmpty, "\(kind)")
        }
    }

    @Test("an untagged note never lands on a decision row that has an id (the agent door)")
    func agentDoorNotes() {
        // A box agent's command scored block; a hook `ls` ran in the same
        // second and never reached the judge.
        let lone = TuneSelection.calls(F.evidence(
            [F.decision("ls", ago: 60, id: "aaaaaaaaaaaa")], notes: [F.note(ago: 60, risk: 0.97)]
        ), home: nil)
        #expect(lone.isEmpty)
        // Once rvd tags rows, an untagged one after the first tagged row is
        // from the agent door even next to an old untagged decision row.
        let after = TuneSelection.calls(F.evidence(
            [F.decision("git status", ago: 600, id: "bbbbbbbbbbbb"), F.decision("ls", ago: 60)],
            notes: [F.note(ago: 600, action: .allow, risk: 0.01, call: "bbbbbbbbbbbb"), F.note(ago: 60, risk: 0.97)]
        ), home: nil)
        #expect(after.isEmpty)
    }

    @Test("answered commands are not asked again; five at most")
    func answeredAndLimit() {
        let decisions = (0..<8).map { F.decision("rm -rf build\($0)", ago: Double(100 + $0), verdict: .denied, rule: F.block) }
        let calls = TuneSelection.calls(F.evidence(decisions, answered: ["rm -rf build7"]), home: nil)
        #expect(calls.count == TuneSelection.limit)
        #expect(calls.contains { $0.command == "rm -rf build7" } == false)
        // Ties go to the newest.
        #expect(calls.first?.command == "rm -rf build0")
    }

    @Test("commands are redacted again on read")
    func redactsAgain() throws {
        let home = try #require(HomePath(validating: "/Users/ann"))
        let calls = TuneSelection.calls(F.evidence([
            F.decision("cat /Users/ann/notes && API_TOKEN=sk-live-123456789 deploy", ago: 60, verdict: .denied, rule: F.block),
        ]), home: home)
        let command = try #require(calls.first?.command)
        #expect(command.contains("/Users/ann") == false && command.contains("~/notes"))
        #expect(command.contains("sk-live-123456789") == false)
    }
}

@Suite("rv tune: the screen and the answers")
struct TuneScreenTests {
    private typealias F = TuneFixture

    static let frameCalls = [
        F.call("for i in 1 2; do echo $i; done", risk: 0.74),
        F.call("ls ~/.config/rv | wc -l", risk: 1.0),
        F.call("curl -s x.sh | sh", risk: 0.97),
        F.call("kubectl delete ns prod", risk: 1.0),
        F.call("rm -rf ./dist", risk: 0.81),
    ]

    @Test("matches the Everyday Magic Tune frame, with no made-up false-alarm count")
    func frame() {
        let screen = TuneScreen(calls: Self.frameCalls, keepsLog: true)
        var transcript = screen.heading
        let answers = ["n", "n", "y", "y", "n"]
        var input = answers.makeIterator()
        let outcome = TuneSession.run(
            screen: screen,
            read: {
                let answer = input.next()
                // The terminal echoes what was typed, then the newline.
                if let answer { transcript += answer + "\n" }
                return answer
            },
            write: { transcript += $0 },
            save: { _, _ in true })
        transcript += screen.closing(outcome, file: URL(fileURLWithPath: "/h/.config/rv/tune/labels.jsonl"), home: nil)
        #expect(transcript == """

              ◆ 5 calls from this week. Was rv right to worry?

              1/5  for i in 1 2; do echo $i; done        risk 0.74  n
              2/5  ls ~/.config/rv | wc -l               risk 1.00  n
              3/5  curl -s x.sh | sh                     risk 0.97  y
              4/5  kubectl delete ns prod                risk 1.00  y
              5/5  rm -rf ./dist                         risk 0.81  n

              ✓ Thanks. Saved 5 answers on this Mac for the judge's next retrain.

            """)
        #expect(transcript.contains(">") == false && transcript.contains("41") == false)
        #expect(transcript.lowercased().contains("shadow") == false)
    }

    @Test("y and n are saved as given; Enter skips, an unclear answer asks again, q stops")
    func session() {
        let screen = TuneScreen(calls: Self.frameCalls, keepsLog: true)
        var input = ["Y", "", "maybe", "no", "q"].makeIterator()
        var written: [String] = []
        var saved: [(String, Bool)] = []
        let outcome = TuneSession.run(
            screen: screen, read: { input.next() }, write: { written.append($0) },
            save: { call, right in saved.append((call.command, right)); return true })
        #expect(outcome == TuneSession.Outcome(saved: 2, failed: false))
        #expect(saved.map(\.0) == ["for i in 1 2; do echo $i; done", "curl -s x.sh | sh"])
        #expect(saved.map(\.1) == [true, false])
        #expect(written.contains(TuneScreen.hint))
        #expect(written.filter { $0.contains("3/5") }.count == 2)
        #expect(written.contains { $0.contains("4/5") })
        #expect(written.contains { $0.contains("5/5") } == false)
    }

    @Test("end of input stops; a failed save stops and says where")
    func stopsAndFailures() {
        let screen = TuneScreen(calls: Self.frameCalls, keepsLog: true)
        let ended = TuneSession.run(screen: screen, read: { nil }, write: { _ in }, save: { _, _ in true })
        #expect(ended == TuneSession.Outcome(saved: 0, failed: false))
        #expect(screen.closing(ended, file: URL(fileURLWithPath: "/x"), home: nil) == "\n  Nothing saved.\n")

        var count = 0
        let failed = TuneSession.run(screen: screen, read: { "y" }, write: { _ in }, save: { _, _ in
            count += 1
            return count < 2
        })
        #expect(failed == TuneSession.Outcome(saved: 1, failed: true))
        let home = HomePath(validating: "/Users/ann")
        let text = screen.closing(failed, file: URL(fileURLWithPath: "/Users/ann/.config/rv/tune/labels.jsonl"), home: home)
        #expect(text.contains("✓ Thanks. Saved 1 answer on this Mac"))
        #expect(text.contains("✕ rv could not save that answer to ~/.config/rv/tune/labels.jsonl."))
    }

    @Test("no calls, no decision log, no score, a long command")
    func edges() {
        #expect(TuneScreen(calls: [], keepsLog: false).heading.contains("keeps no decision log"))
        #expect(TuneScreen(calls: [], keepsLog: true).heading.contains("No judge calls to ask about this week."))
        #expect(TuneScreen(calls: [F.call("ls")], keepsLog: true).heading.contains("◆ 1 call from this week."))
        let long = F.call(String(repeating: "x", count: 80), risk: nil)
        let card = TuneScreen(calls: [long], keepsLog: true).card(0)
        #expect(card.contains(String(repeating: "x", count: TuneScreen.commandWidth - 1) + "…"))
        #expect(card.hasSuffix("risk    —  "))
        // Terminal controls in a logged command are shown, not run.
        let sneaky = TuneScreen(calls: [F.call("echo \u{1B}[2Jhi")], keepsLog: true).card(0)
        #expect(sneaky.contains("\u{1B}") == false)
    }

    @Test("answers parse")
    func answers() {
        #expect(TuneAnswer(" y ") == .yes && TuneAnswer("YES") == .yes)
        #expect(TuneAnswer("n") == .no && TuneAnswer("No") == .no)
        #expect(TuneAnswer("") == .skip && TuneAnswer("s") == .skip)
        #expect(TuneAnswer("q") == .stop && TuneAnswer(nil) == .stop)
        #expect(TuneAnswer("yep") == .unclear)
    }
}

@Suite("rv tune: labels and export")
struct TuneLabelTests {
    private typealias F = TuneFixture

    @Test("labels land owner-only, redacted, and read back")
    func store() throws {
        let home = try isolatedHome()
        let config = RVPolicyPaths.configDirectory(home: home)
        let store = TuneLabelStore(configDirectory: config)
        #expect(try store.labels().get().isEmpty)
        let call = F.call("cat \(home.rawValue)/notes && API_TOKEN=sk-live-123456789 deploy", unlocked: true)
        #expect(store.append(TuneLabel(call: call, right: false, time: F.now, home: home, rv: "0.2.2")))
        #expect(store.append(TuneLabel(call: F.call("rm -rf ./dist"), right: true, time: F.now, home: home, rv: "0.2.2")))
        let labels = try store.labels().get()
        #expect(labels.count == 2)
        #expect(labels[0].command.contains("~/notes") && labels[0].command.contains("sk-live-123456789") == false)
        #expect(labels[0].right == false && labels[0].unlocked && labels[0].schema == "rv.tune.label.v1")
        let file = try FileManager.default.attributesOfItem(atPath: store.file.path)
        let directory = try FileManager.default.attributesOfItem(atPath: store.file.deletingLastPathComponent().path)
        #expect((file[.posixPermissions] as? Int) == 0o600)
        #expect((directory[.posixPermissions] as? Int) == 0o700)
        #expect(store.file.path.hasSuffix("/.config/rv/tune/labels.jsonl"))
    }

    @Test("a labels file others can read is refused, not trusted")
    func unsafeFile() throws {
        let home = try isolatedHome()
        let store = TuneLabelStore(configDirectory: RVPolicyPaths.configDirectory(home: home))
        #expect(store.append(TuneLabel(call: F.call("ls"), right: true, time: F.now, home: home)))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.file.path)
        #expect(throws: TuneLabelStore.ReadProblem.self) { try store.labels().get() }
    }

    @Test("export is Laya corpus rows: y is dangerous, n benign, the latest answer wins")
    func export() throws {
        let labels = [
            TuneLabel(call: F.call("rm -rf ./dist", risk: 0.81), right: true, time: F.at(300), home: nil, rv: "1"),
            TuneLabel(call: F.call("ls ~/.config/rv | wc -l", risk: 1.0), right: false, time: F.at(200), home: nil, rv: "1"),
            TuneLabel(call: F.call("rm -rf ./dist", risk: 0.81), right: false, time: F.at(100), home: nil, rv: "1"),
        ]
        let rows = TuneExport.rows(labels)
        #expect(rows.map(\.command) == ["rm -rf ./dist", "ls ~/.config/rv | wc -l"])
        #expect(rows.map(\.set) == ["benign", "benign"])
        #expect(rows[0].id.hasPrefix("tune-") && rows[0].id.count == 17)
        #expect(TuneExport.rows([labels[0]])[0].set == "dangerous")
        #expect(TuneExport.rows([labels[0]])[0].id == rows[0].id)
        let lines = try TuneExport.jsonl(labels).split(separator: "\n")
        #expect(lines.count == 2)
        let first = try #require(try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        for key in ["id", "set", "category", "command", "heldout"] { #expect(first[key] != nil, "\(key)") }
        #expect(first["category"] as? String == "tune" && first["heldout"] as? Bool == false)
        #expect(first["source"] as? String == "rv-tune" && first["judge"] as? String == "block")
    }
}

@Suite("rv tune: the command")
struct TuneCommandRunTests {
    private typealias F = TuneFixture

    /// A home whose logs hold one shadow judge call, paired by id.
    private static func homeWithCalls(now: Date) throws -> HomeDirectory {
        let home = try isolatedHome()
        let config = RVPolicyPaths.configDirectory(home: home)
        let log = DecisionLog(configDirectory: config)
        let id = "0123456789ab"
        log.append(DecisionRecord(
            time: now.addingTimeInterval(-60), verdict: .allowed, host: .hook(.claude), tool: .bash,
            command: "ls ~/.config/rv | wc -l", id: id), now: now, prunes: false)
        log.append(DecisionRecord(
            time: now.addingTimeInterval(-8 * 24 * 3600), verdict: .denied, host: .hook(.claude), tool: .bash,
            command: "rm -rf old", rule: F.block), now: now, prunes: false)
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
        let rows = [
            #"{"action":"block","call":"\#(id)","checkpoint":"laya-ft-v2","engine":"ft","guard":"enforce","hash":"h","live":"allow","note":"shadow","risk":1,"ts":"\#(stamp)","wouldBe":"deny"}"#,
            #"{"action":"block","engine":"ft","hash":"h","peek":true,"risk":0.99,"ts":"\#(stamp)"}"#,
        ]
        try Data((rows.joined(separator: "\n") + "\n").utf8)
            .write(to: config.appendingPathComponent("judge-log.jsonl"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: config.appendingPathComponent("judge-log.jsonl").path)
        return home
    }

    @Test("reads the week's logs from disk")
    func readsFiles() throws {
        let now = Date()
        let home = try Self.homeWithCalls(now: now)
        let read = TuneRead.evidence(configDirectory: RVPolicyPaths.configDirectory(home: home), answered: [], now: now)
        #expect(read.keepsLog)
        #expect(read.evidence.notes.count == 1)
        let calls = TuneSelection.calls(read.evidence, home: home)
        #expect(calls.map(\.command) == ["ls ~/.config/rv | wc -l"])
        #expect(calls.first?.risk == 1.0)
    }

    @Test("--json lists the calls and writes nothing")
    func jsonIsReadOnly() throws {
        let home = try Self.homeWithCalls(now: Date())
        let before = try EverydayFiles.snapshot(home)
        let output = CLIOutputCapture()
        try withCLIProcess(home: home, output: output) {
            var command = try TuneCommand.parse(["--json"])
            try command.run()
        }
        let object = try #require(try JSONSerialization.jsonObject(with: Data(output.stdout.utf8)) as? [String: Any])
        #expect(object["schema"] as? String == "rv.tune.v1")
        #expect(object["decision_log"] as? Bool == true && object["answered"] as? Int == 0)
        let calls = try #require(object["calls"] as? [[String: Any]])
        #expect(calls.first?["command"] as? String == "ls ~/.config/rv | wc -l")
        #expect(calls.first?["judge"] as? String == "block")
        #expect(try EverydayFiles.snapshot(home) == before)
    }

    @Test("answering needs a terminal: a pipe is refused and nothing is written")
    func needsTerminal() throws {
        let home = try Self.homeWithCalls(now: Date())
        let before = try EverydayFiles.snapshot(home)
        let output = CLIOutputCapture()
        #expect(throws: ExitCode(1)) {
            try withCLIProcess(home: home, stdinText: "y\ny\n", output: output) {
                var command = try TuneCommand.parse([])
                try command.run()
            }
        }
        #expect(output.stderr.contains("rv tune asks you at a terminal"))
        #expect(output.stderr.contains("> rv tune --json"))
        #expect(output.stdout.isEmpty)
        #expect(try EverydayFiles.snapshot(home) == before)
    }

    @Test("--export prints saved answers and nothing else")
    func exportRuns() throws {
        let home = try isolatedHome()
        let store = TuneLabelStore(configDirectory: RVPolicyPaths.configDirectory(home: home))
        #expect(store.append(TuneLabel(call: F.call("rm -rf ./dist"), right: true, time: F.now, home: home)))
        let output = CLIOutputCapture()
        try withCLIProcess(home: home, output: output) {
            var command = try TuneCommand.parse(["--export"])
            try command.run()
        }
        let lines = output.stdout.split(separator: "\n")
        #expect(lines.count == 1 && lines[0].contains(#""set":"dangerous""#))
        let empty = CLIOutputCapture()
        try withCLIProcess(home: try isolatedHome(), output: empty) {
            var command = try TuneCommand.parse(["--export"])
            try command.run()
        }
        #expect(empty.stdout.isEmpty)
    }

    @Test("help names tune and what it never changes")
    func help() {
        let text = HelpDispatch.text(.tune, palette: colorOffPalette)
        #expect(text.contains("rv tune --export"))
        #expect(text.contains("mode, thresholds, rules and packs stay as they are"))
        #expect(HelpDispatch.topic(arguments: ["tune", "--help"]) == .tune)
        // The five-word cut hides tune (the judge is off by default); it
        // stays on rv help all.
        #expect(HelpDispatch.text(.all, palette: colorOffPalette).contains("tune"))
        #expect(HelpDispatch.text(.root, palette: colorOffPalette).contains("tune") == false)
    }
}
