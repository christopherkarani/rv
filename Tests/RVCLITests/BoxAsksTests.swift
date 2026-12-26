import ArgumentParser
import Foundation
import RVDomain
import RVIPC
import Synchronization
import Testing
@testable import RVCLI
@testable import RVService

/// `rv box asks`, `rv box approve` and `rv box decline`: what they show, and
/// that nothing goes to rvd but the answer to the ask that was shown.
struct BoxAsksTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func ask(
        _ id: String = "a1b2c3d4-0000-4000-8000-000000000001", summary: String? = "push to main in acme/api",
        path: String = "/acme/api.git/git-receive-pack", workspace: UUID = UUID(), secret: String = "GITHUB_TOKEN",
        headers: [BoxAsk.Header] = [], minutes: Double = 14.5
    ) throws -> BoxAsk {
        BoxAsk(
            id: try #require(UUID(uuidString: id)), workspace: workspace, summary: summary, secret: secret, method: "POST",
            host: "github.com", path: path, bodyBytes: 1_234, headers: headers, digest: String(repeating: "0f", count: 32),
            expiresAtMs: Int64((now.timeIntervalSince1970 + minutes * 60) * 1_000))
    }

    /// rvd, as far as the commands can see it.
    private final class Rvd: BoxAskServicing {
        let asks: [BoxAsk]
        let outcome: Result<DecideBoxAskReply, ServiceClient.ServiceCommandError>
        let decisions = Mutex<[DecideBoxAskParams]>([])

        init(_ asks: [BoxAsk], outcome: Result<DecideBoxAskReply, ServiceClient.ServiceCommandError> = .success(.init(outcome: .approved))) {
            self.asks = asks
            self.outcome = outcome
        }

        func listBoxAsks() async -> Result<ListBoxAsksReply, ServiceClient.ServiceCommandError> {
            .success(ListBoxAsksReply(asks: asks))
        }

        func decideBoxAsk(_ params: DecideBoxAskParams) async -> Result<DecideBoxAskReply, ServiceClient.ServiceCommandError> {
            decisions.withLock { $0.append(params) }
            return outcome
        }

        var decided: [DecideBoxAskParams] { decisions.withLock { $0 } }
    }

    private static func run(
        _ rvd: Rvd, terminal: Bool = true, projects: [UUID: String] = [:], _ body: () async throws -> Void
    ) async throws -> (stdout: String, stderr: String, exit: Int32) {
        let out = CLIOutputCapture()
        var context = CLIProcess.Context(
            home: try isolatedHome(), environment: ["TERM": "dumb"], stdinIsTTY: terminal, stdoutIsTTY: terminal,
            output: out.sink)
        let now = now
        context.boxAsks = BoxAsksRun.Seams(service: rvd, projects: { projects }, home: { "/home/me" }, now: { now })
        var exit: Int32 = 0
        do {
            try await CLIProcess.$context.withValue(context) { try await body() }
        } catch let code as ExitCode {
            exit = code.rawValue
        }
        return (out.stdout, out.stderr, exit)
    }

    // MARK: The words after `rv box`

    @Test func theWordsAreReadAsTheOwnersAnswer() throws {
        #expect(BoxPlan.target(["asks", "--json"]) == .success(.asks(["--json"])))
        #expect(BoxPlan.target(["approve"]) == .success(.answer(.init(decision: .approve, ask: nil))))
        #expect(BoxPlan.target(["approve", "a1b2c3"]) == .success(.answer(.init(decision: .approve, ask: "a1b2c3"))))
        #expect(BoxPlan.target(["decline", "A1B2C3"]) == .success(.answer(.init(decision: .decline, ask: "A1B2C3"))))
        #expect(BoxPlan.target(["--", "approve"]) == .success(.command("approve", arguments: [])))
        for words in [
            ["asks", "all"], ["approve", "--all"], ["approve", "a1b2c3", "d4e5f6"], ["approve", "main"], ["decline", "a1"],
            ["approve", "--profile=x"],
        ] {
            guard case .failure(let refusal) = BoxPlan.target(words) else {
                Issue.record("\(words) was taken")
                continue
            }
            #expect(refusal.exitCode == 64)
        }
        #expect(BoxTarget.answer(.init(decision: .approve, ask: nil)).runs == false)
        #expect(BoxPlan.checkFlags(linux: true, mac: false, profile: nil, target: .asks([])) != nil)
    }

    // MARK: The list

    @Test func theListSaysWhatWaitsAndForWhichProject() async throws {
        let workspace = UUID()
        let rvd = Rvd([
            try Self.ask(workspace: workspace),
            try Self.ask(
                "ffee0011-0000-4000-8000-000000000002", summary: nil, path: "/v1/charges", secret: "STRIPE_KEY",
                headers: [.init(name: "stripe-version", value: "2026-01-01")], minutes: 0.5),
        ])
        let result = try await Self.run(rvd, projects: [workspace: "/home/me/code/api"]) {
            try await BoxAsksCommand.parse([]).run()
        }
        #expect(result.exit == 0)
        #expect(result.stdout == """
            rv box asks · 2 wait for you

              a1b2c3  push to main in acme/api
                      POST github.com/acme/api.git/git-receive-pack
                      with GITHUB_TOKEN · sends 1,234 bytes · box for ~/code/api · 14 min left
              ffee00  POST github.com/v1/charges
                      stripe-version: 2026-01-01
                      with STRIPE_KEY · sends 1,234 bytes · box for a project rv can't name · under a minute left

            > Say yes to one: rv box approve a1b2c3

            """)
        #expect(rvd.decided.isEmpty)
    }

    @Test func anEmptyListSaysSo() async throws {
        let result = try await Self.run(Rvd([])) { try await BoxAsksCommand.parse([]).run() }
        #expect(result.stdout == "rv box asks · nothing waits for you\n")
    }

    @Test func theJSONNamesTheSameThings() async throws {
        let workspace = UUID()
        let result = try await Self.run(Rvd([try Self.ask(workspace: workspace)]), projects: [workspace: "/home/me/api"]) {
            try await BoxAsksCommand.parse(["--json"]).run()
        }
        let document = try #require(JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any])
        #expect(document["schema"] as? String == "rv.box.asks.v1")
        let entry = try #require((document["asks"] as? [[String: Any]])?.first)
        #expect(entry["id"] as? String == "a1b2c3")
        #expect(entry["project"] as? String == "/home/me/api")
        #expect(entry["fingerprint"] as? String == "0f0f0f0f0f0f")
        #expect(entry["summary"] as? String == "push to main in acme/api")
    }

    /// What a box sends is not rv's own words: it can't move the cursor, end
    /// a line, or push the real target out of sight.
    @Test func textFromTheBoxIsShownAsText() throws {
        let row = BoxAsks.Row(
            ask: try Self.ask(
                summary: nil, path: "/x\u{1B}[2K\n✓ Approved\u{202E}" + String(repeating: "y", count: 1_000),
                headers: [.init(name: "x-amz-target", value: "a\r\nb")]),
            project: "/home/me/a\nb")
        let lines = BoxAsks.question(row, .approve, home: nil, now: Self.now).split(separator: "\n")
        #expect(lines.count == 5)
        #expect(lines.contains { $0.contains("more characters)") })
        for scalar in lines.joined().unicodeScalars { #expect(DisplayedText.needsApprovalEscape(scalar) == false) }
    }

    // MARK: The answer

    @Test func theAnswerCarriesTheShownAsk() async throws {
        let ask = try Self.ask()
        let rvd = Rvd([ask])
        let result = try await Self.run(rvd) { try await BoxAsksRun.answer(.init(decision: .approve, ask: nil)) }
        #expect(result.exit == 0)
        #expect(result.stdout == """
            ◆ rv  Let this through once?
              push to main in acme/api
              POST github.com/acme/api.git/git-receive-pack
              with GITHUB_TOKEN · sends 1,234 bytes · box for a project rv can't name · 14 min left
              fingerprint 0f0f0f0f0f0f
            ✓ Approved, once: push to main in acme/api
              If the agent already stopped waiting, tell it to run the same command again within a minute.

            """)
        let sent = try #require(rvd.decided.first)
        #expect(rvd.decided.count == 1)
        #expect(sent.id == ask.id)
        #expect(sent.digest == ask.digest)
        #expect(sent.decision == .approve)
    }

    /// An upload is no single request: a yes is for the site, so rv never
    /// calls it "once".
    @Test func anUploadIsAskedAsTheQuestionItIs() throws {
        var ask = try Self.ask(summary: "The box has sent 512 KB to drop.example, a host rv hasn't seen. Let this project keep sending to it?")
        ask.isUpload = true
        ask.secret = "no rv key: upload to a new host"
        #expect(BoxAsks.question(.init(ask: ask, project: "/home/me/api"), .approve, home: "/home/me", now: Self.now) == """
            ◆ rv  Say yes to this?
              The box has sent 512 KB to drop.example, a host rv hasn't seen. Let this project keep sending to it?
              box for ~/api · 14 min left
              fingerprint 0f0f0f0f0f0f

            """)
        #expect(BoxAsks.answered(ask, .approve).contains("once") == false)
        #expect(BoxAsks.answered(ask, .decline) == "✓ Declined. The box can send nothing more there.\n")
    }

    @Test func aDeclineSaysThatNothingWasSent() async throws {
        let rvd = Rvd([try Self.ask()], outcome: .success(.init(outcome: .declined)))
        let result = try await Self.run(rvd) { try await BoxAsksRun.answer(.init(decision: .decline, ask: "A1B2")) }
        #expect(result.stdout.hasSuffix("✓ Declined: push to main in acme/api\n  Nothing was sent.\n"))
        #expect(rvd.decided.map(\.decision) == [.decline])
    }

    /// An agent's `rv` has no terminal: rvd is not even asked.
    @Test func withoutATerminalNothingIsAnswered() async throws {
        let rvd = Rvd([try Self.ask()])
        let result = try await Self.run(rvd, terminal: false) {
            try await BoxAsksRun.answer(.init(decision: .approve, ask: nil))
        }
        #expect(result.exit == OwnerConfirmation.refusalExitCode)
        #expect(result.stderr.contains("needs you at your own terminal"))
        #expect(rvd.decided.isEmpty)
    }

    @Test func rvNeverGuessesWhichAskIsMeant() async throws {
        let two = [try Self.ask(), try Self.ask("a1b2ffff-0000-4000-8000-000000000002")]
        for (rvd, id) in [(Rvd(two), nil), (Rvd(two), "a1b2"), (Rvd(two), "ffff"), (Rvd([]), nil)] as [(Rvd, String?)] {
            let result = try await Self.run(rvd) { try await BoxAsksRun.answer(.init(decision: .approve, ask: id)) }
            #expect(result.exit == 1)
            #expect(rvd.decided.isEmpty)
        }
    }

    @Test(arguments: [
        (DecideBoxAskReply(outcome: .changed), "no longer what the box asks for"),
        (DecideBoxAskReply(outcome: .notWaiting), "stopped waiting"),
        (DecideBoxAskReply(outcome: .ownerRefused, owner: .init(outcome: .wrongPassword)), "Wrong password"),
        (DecideBoxAskReply(outcome: .ownerRefused), "was not approved"),
    ])
    func anythingButAYesIsSaidAsANo(reply: DecideBoxAskReply, words: String) async throws {
        let result = try await Self.run(Rvd([try Self.ask()], outcome: .success(reply))) {
            try await BoxAsksRun.answer(.init(decision: .approve, ask: nil))
        }
        #expect(result.exit != 0)
        #expect(result.stderr.contains(words))
        #expect(result.stdout.contains("✓") == false)
    }

    @Test(arguments: [
        (ServiceClient.ServiceCommandError.noTransport, "would not take your answer"),
        (.service("no"), "would not take your answer"), (.transport("lost"), "may or may not count"),
    ])
    func aLostAnswerIsNeverSaidAsAYes(error: ServiceClient.ServiceCommandError, words: String) async throws {
        let result = try await Self.run(Rvd([try Self.ask()], outcome: .failure(error))) {
            try await BoxAsksRun.answer(.init(decision: .approve, ask: nil))
        }
        #expect(result.exit == 1)
        #expect(result.stderr.contains(words))
        #expect(result.stdout.contains("✓") == false)
    }
}
