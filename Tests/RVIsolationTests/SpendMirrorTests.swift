import Foundation
import RVDomain
import Testing
@testable import RVIsolation

/// What box agents spent: the guest script writes each model call's usage
/// as a `use` row (numbers and a model name only), the holder mirrors it to
/// the Mac, and `SpendMirror` reads it for `rv usage` and the budget stop.
@Suite("Spend from the box steps mirror")
struct SpendMirrorTests {
    @Test(.enabled(if: BoxStepsWireTests.python != nil)) func eachAgentsUsageBecomesUseRows() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-spend-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let logs: [(String, [String])] = [
            (".claude/projects/-rv-project-tree/a.jsonl", [
                // One reply, written once per content block; the last line has the final usage.
                #"{"type":"assistant","timestamp":"2026-12-20T10:00:00Z","message":{"id":"msg_1","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":1,"cache_read_input_tokens":5000,"cache_creation_input_tokens":300},"content":[{"type":"text","text":"hi"}]}}"#,
                #"{"type":"assistant","timestamp":"2026-12-20T10:00:01Z","message":{"id":"msg_1","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":200,"cache_read_input_tokens":5000,"cache_creation_input_tokens":300},"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}"#,
                // A helper agent's call costs too.
                #"{"type":"assistant","isSidechain":true,"timestamp":"2026-12-20T10:00:02Z","message":{"id":"msg_2","model":"claude-haiku-5-5","usage":{"input_tokens":5,"output_tokens":20},"content":[]}}"#,
                #"{"type":"assistant","timestamp":"2026-12-20T10:00:03Z","message":{"id":"msg_3","model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0},"content":[{"type":"text","text":"x"}]}}"#,
            ]),
            (".codex/sessions/2026/12/20/rollout-2026-12-20T10-00-00-a.jsonl", [
                #"{"type":"turn_context","timestamp":"2026-12-20T10:00:00Z","payload":{"model":"gpt-5.2-codex"}}"#,
                #"{"type":"event_msg","timestamp":"2026-12-20T10:00:05Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50},"total_token_usage":{"total_tokens":1050}}}}"#,
            ]),
            (".pi/agent/sessions/--rv-project-tree--/a.jsonl", [
                #"{"type":"message","id":"e1","message":{"role":"assistant","model":"claude-sonnet-5-5","timestamp":1797760800000,"usage":{"input":100,"output":10,"cacheRead":0,"cacheWrite":0,"cost":{"total":0.0012}},"content":[{"type":"text","text":"ok"}],"stopReason":"stop"}}"#,
            ]),
        ]
        for (path, lines) in logs {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
        func uses(_ path: String) throws -> [String] {
            let log = try #require(BoxStepsLog(path))
            let words = BoxTurnCall.steps(log, from: try #require(BoxStepsOffset(0))).words
            let answer = BoxStepsAnswer.parse(try Self.run(words, home: home), read: true)
            guard case .read(_, _, let rows) = try #require(answer) else { return [] }
            return rows.filter { $0.contains(#""k":"use""#) }
        }
        #expect(try uses(logs[0].0) == [
            #"{"t":1797760800.0,"k":"use","id":"msg_1","m":"claude-opus-5-5","i":10,"o":1,"cr":5000,"cw":300}"#,
            #"{"t":1797760801.0,"k":"use","id":"msg_1","m":"claude-opus-5-5","i":10,"o":200,"cr":5000,"cw":300}"#,
            #"{"t":1797760802.0,"k":"use","id":"msg_2","m":"claude-haiku-5-5","i":5,"o":20}"#,
        ])
        #expect(try uses(logs[1].0) == [
            #"{"t":1797760800.0,"k":"use","m":"gpt-5.2-codex"}"#,
            #"{"t":1797760805.0,"k":"use","id":"tt1050","m":"gpt-5.2-codex","i":200,"o":50,"cr":800}"#,
        ])
        #expect(try uses(logs[2].0) == [
            #"{"t":1797760800.0,"k":"use","id":"e1","m":"claude-sonnet-5-5","i":100,"o":10,"c":1200}"#,
        ])
    }

    @Test func theMirrorSumsUseRowsAndReadsOnlyNewBytes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-spend-root-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let box = root.appendingPathComponent("steps/0123abcd")
        try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        try "/Users/chris/CodingProjects/rv-app\n".write(
            to: box.appendingPathComponent(BoxStepsRecord.folderName), atomically: true, encoding: .utf8)
        let claudeLog = try #require(BoxStepsLog(".claude/projects/-rv-app/a.jsonl"))
        let file = box.appendingPathComponent(BoxStepsRecord.fileName(claudeLog))
        try ([
            #"{"t":1797760800,"k":"said","s":"hi"}"#,
            #"{"t":1797760800,"k":"use","id":"msg_1","m":"claude-opus-5-5","i":10,"o":1,"cr":5000,"cw":300}"#,
            #"{"t":1797760801,"k":"use","id":"msg_1","m":"claude-opus-5-5","i":10,"o":200,"cr":5000,"cw":300}"#,
        ].joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)

        let mirror = SpendMirror(stateRoot: root.path)
        let first = mirror.samples()
        #expect(first.count == 2)
        #expect(first.allSatisfy { $0.agent == "claude" && $0.project == "/Users/chris/CodingProjects/rv-app" && $0.payer == .plan })
        let ledger = SpendLedger(samples: first)
        #expect(ledger.samples.count == 1, "one call, kept once, with its final usage")
        #expect(ledger.samples.first?.tokens.output == 200)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((#"{"t":1797760900,"k":"use","id":"msg_2","m":"claude-opus-5-5","i":1000,"o":1000}"# + "\n").utf8))
        try handle.close()
        let second = SpendLedger(samples: mirror.samples())
        #expect(second.samples.count == 2)
        // 10×$4 + 200×$20 + 5,000×$0.20 + 300×$5 per MTok, then 1,000×$4 + 1,000×$20.
        #expect(second.samples.map { $0.cost()?.micros } == [6_540, 24_000])
    }

    static func run(_ words: [String], home: URL) throws -> String {
        let process = Process()
        let python = try #require(BoxStepsWireTests.python)
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = Array(BoxStepsWire.guestArguments.dropFirst()) + words
        process.environment = ["RV_STEPS_HOME": home.path]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// The box proxy's line (`SpendLine`): spent only with a budget it can
/// trust and a counted sum at or past it.
@Suite("Spend line for the box proxy")
struct SpendLineTests {
    @Test func spentOnlyPastATrustedLine() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-spend-line-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let box = root.appendingPathComponent("steps/0123abcd")
        let config = root.appendingPathComponent("config")
        try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        let now = 1_797_760_800.0
        // $4.00 of Opus 5.5 input today.
        try (#"{"t":1797760700.0,"k":"use","id":"m1","m":"claude-opus-5-5","i":1000000}"# + "\n")
            .write(to: box.appendingPathComponent(".claude~projects~x~a.jsonl"), atomically: true, encoding: .utf8)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let file = SpendBudgetFile(configDirectory: config)
        func line() -> SpendLine {
            SpendLine(mirror: SpendMirror(stateRoot: root.path), budgetFile: file,
                      calendar: SpendCalendar(calendar: calendar), refresh: 0, now: { now })
        }
        #expect(line().isSpent() == false)
        #expect(file.save(SpendBudget(daily: .dollars(5))))
        #expect(line().isSpent() == false)
        #expect(file.save(SpendBudget(daily: .dollars(4))))
        #expect(line().isSpent())
        try Data("not json".utf8).write(to: file.url)
        #expect(line().isSpent() == false)
    }

    @Test func eachNoticeOncePerDay() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-spend-notice-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let day = SpendDay(year: 2026, month: 12, day: 20)
        let warned = SpendBudgetVerdict.warned(spent: .dollars(16, cents: 20), limit: .dollars(20))
        #expect(SpendNotice.text(warned, estimate: true) == "Your agents have used 81% of today's budget (≈ $16.20 of $20).")
        #expect(SpendNotice.claim(warned, day: day, configDirectory: root))
        #expect(SpendNotice.claim(warned, day: day, configDirectory: root) == false)
        let spent = SpendBudgetVerdict.spent(spent: .dollars(20), limit: .dollars(20))
        #expect(SpendNotice.claim(spent, day: day, configDirectory: root))
        #expect(SpendNotice.text(spent, estimate: false)?.contains("rv usage +10 today") == true)
        // Tomorrow starts over, and yesterday's claims go.
        #expect(SpendNotice.claim(warned, day: SpendDay(year: 2026, month: 12, day: 21), configDirectory: root))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["budget-notice-2026-12-21-warned"])
        #expect(SpendNotice.claim(.under(spent: .zero, limit: .dollars(20)), day: day, configDirectory: root) == false)
    }
}
