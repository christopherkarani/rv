import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVIPC
import RVPolicy
@testable import RVCLI
import RVPresentation

/// `rv unlock CODE --always` at the owner's terminal: the rv ink lines of
/// the agreed mockup, and one `✕` line with nothing sent for every stop rv
/// never always-allows. rvd's own checks are proved in RVServiceTests
/// (`AlwaysAllowRedeemTests`).
@Suite("rv unlock --always")
struct AlwaysAllowCommandTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)

    /// A home with `~/code/app` (a repo) and `~/loose` (not one), and a
    /// pending code for `command` stopped by `rule` in `folder`.
    func pending(
        _ command: String, rule: String, in folder: String
    ) async throws -> (home: HomeDirectory, code: String, store: AllowOnceStore) {
        let home = try isolatedHome()
        for path in ["code/app/.git", "code/app/src", "loose"] {
            try FileManager.default.createDirectory(
                atPath: home.rawValue + "/" + path, withIntermediateDirectories: true)
        }
        let store = AllowOnceCLI.store(home: home)
        let code = try await store.mint(
            matchingView: MatchingView(command), cwd: wd(home.rawValue + "/" + folder),
            ruleID: RuleID(rawValue: rule), tty: tty, now: now)
        return (home, code.rawValue, store)
    }

    func rvd(_ reply: AttestTTYRedemptionReply, store: AllowOnceStore) -> (ScriptedTransport, ServiceClient) {
        let transport = ScriptedTransport(
            ack: HelloAckView(protocolName: "rv.ipc.v1", serviceSemver: "1.0.0", status: .ok),
            responseResult: .attestTTYRedemption(reply))
        return (transport, ServiceClient(transport: transport, allowOnceDirectory: store.baseDirectory))
    }

    func run(
        _ code: String, home: HomeDirectory, client: ServiceClient, out: CLIOutputCapture
    ) async throws {
        try await withCLIProcess(
            home: home, stdinIsTTY: true, stdoutIsTTY: true, ownerAuthOutcome: .authenticated, output: out
        ) {
            let ctx = CommandContext.current(command: "allow-once", json: false, robot: false, plain: true, noColor: true)
            try await AlwaysAllowRun.run(code: code, ctx: ctx, now: now, client: client)
        }
    }

    @Test func savedShowsTheMockupLines() async throws {
        let stop = try await pending("rm -rf /opt/cache/pnpm", rule: "core.filesystem:rm-rf-general", in: "code/app/src")
        let repo = stop.home.rawValue + "/code/app"
        let (transport, client) = rvd(
            AttestTTYRedemptionReply(
                planted: true, epoch: "e", presence: OwnerConfirmation.expectedPresence, alwaysRepo: repo,
                alwaysSeconds: 0.1, alwaysCommand: "rm -rf /opt/cache/pnpm"),
            store: stop.store)
        let out = CLIOutputCapture()
        try await run(stop.code, home: stop.home, client: client, out: out)
        let lines = out.stdout.split(separator: "\n").map(String.init)
        #expect(lines.count == 3, "\(out.stdout)")
        #expect(lines.first?.hasPrefix("✓ \(OwnerAuthWording.short) [") == true)
        #expect(lines.dropFirst().first == "✓ Always allowed in ~/code/app: rm -rf /opt/cache/pnpm [0.1s]")
        #expect(lines.last == "  take it back: rv allowlist remove 'rm -rf /opt/cache/pnpm'")
        // The attest asked rvd for always.
        let sent = try #require(transport.sends.first)
        guard case .attestTTYRedemption(let params) = try IPCJSON.decode(IPCRequest.self, from: sent).method else {
            Issue.record("--always must attest")
            return
        }
        #expect(params.always == true)
        #expect(await stop.store.list(now: now).contains { $0.kind == .granted })
    }

    /// Refused before any prompt, from the stop's rule or folder: one line,
    /// exit 2, nothing sent to rvd, the code still live.
    @Test(arguments: [
        ("git reset --hard", "core.git:reset-hard", "code/app", "No always for this one: it loses work. Once: rv unlock CODE"),
        ("git clean -fd", "core.git:clean-force", "code/app", "No always for this one: it loses work. Once: rv unlock CODE"),
        ("git push --force origin main", "core.git:push-force-long", "code/app",
         "No always for this one: it rewrites a branch other people share. Once: rv unlock CODE"),
        ("rm -rf /opt/cache/pnpm", "core.filesystem:rm-rf-general", "loose",
         "No always here: the stop wasn't in a git repo. Once: rv unlock CODE"),
    ])
    func refusedBeforeAnyPrompt(_ command: String, _ rule: String, _ folder: String, _ line: String) async throws {
        let stop = try await pending(command, rule: rule, in: folder)
        let (transport, client) = rvd(AttestTTYRedemptionReply(planted: true, epoch: "e"), store: stop.store)
        let out = CLIOutputCapture()
        await #expect(throws: ExitCode(2)) {
            try await run(stop.code, home: stop.home, client: client, out: out)
        }
        #expect(out.stderr == "✕ " + line.replacingOccurrences(of: "CODE", with: stop.code) + "\n")
        #expect(out.stdout.isEmpty)
        #expect(transport.sendCount == 0)
        #expect(await stop.store.validatePending(code: stop.code, now: now) != nil)
    }

    /// rvd's own check refused (it re-reads the command): the same line.
    @Test func rvdRefusalIsOneLine() async throws {
        let stop = try await pending("cat ~/.ssh/id_rsa", rule: "core.filesystem:rm-rf-general", in: "code/app")
        let (_, client) = rvd(
            AttestTTYRedemptionReply(planted: false, epoch: "e", alwaysRefused: .protected), store: stop.store)
        let out = CLIOutputCapture()
        await #expect(throws: ExitCode(2)) {
            try await run(stop.code, home: stop.home, client: client, out: out)
        }
        #expect(out.stderr == "✕ No always for this one: it touches secrets or rv's own files.\n")
        #expect(out.stdout.isEmpty)
        #expect(await stop.store.validatePending(code: stop.code, now: now) != nil)
    }

    /// An rvd older than this rv ignores `always` and plants once only.
    @Test func anOlderRvdThatSavedNothingSaysSo() async throws {
        let stop = try await pending("rm -rf /opt/cache/pnpm", rule: "core.filesystem:rm-rf-general", in: "code/app")
        let (_, client) = rvd(
            AttestTTYRedemptionReply(planted: true, epoch: "e", presence: OwnerConfirmation.expectedPresence),
            store: stop.store)
        let out = CLIOutputCapture()
        await #expect(throws: ExitCode(1)) {
            try await run(stop.code, home: stop.home, client: client, out: out)
        }
        #expect(out.stderr.contains(AlwaysAllowCLI.olderServiceLine))
        #expect(out.stdout.contains("Always allowed") == false)
    }

    /// An agent (no terminal, or `--json`) is refused like `rv unlock`.
    @Test func notFromAnAgent() async throws {
        let stop = try await pending("rm -rf /opt/cache/pnpm", rule: "core.filesystem:rm-rf-general", in: "code/app")
        let out = CLIOutputCapture()
        try await withCLIProcess(home: stop.home, stdinIsTTY: false, stdoutIsTTY: false, output: out) {
            var command = try AllowOnceRedeem.parse([stop.code, "--always"])
            await #expect(throws: ExitCode(2)) {
                try await command.run()
            }
            var robot = try AllowOnceRedeem.parse(["--json", stop.code, "--always"])
            await #expect(throws: ExitCode(2)) {
                try await robot.run()
            }
        }
        #expect(out.stderr.hasPrefix("rv allow-once: requires an interactive TTY"))
        #expect(await stop.store.validatePending(code: stop.code, now: now) != nil)
        let allowlist = AllowlistStore(baseDirectory: RVPolicyPaths.configDirectory(home: stop.home))
        #expect(allowlist.loadForValidate(workspacePath: nil) == .missing)
    }

    /// Without the owner's check (the test seam not set), nothing is asked of rvd.
    @Test func notWithoutTheOwner() async throws {
        let stop = try await pending("rm -rf /opt/cache/pnpm", rule: "core.filesystem:rm-rf-general", in: "code/app")
        let (transport, client) = rvd(AttestTTYRedemptionReply(planted: true, epoch: "e"), store: stop.store)
        let out = CLIOutputCapture()
        try await withCLIProcess(home: stop.home, stdinIsTTY: true, stdoutIsTTY: true, output: out) {
            let ctx = CommandContext.current(command: "allow-once", json: false, robot: false, plain: true, noColor: true)
            await #expect(throws: ExitCode.self) {
                try await AlwaysAllowRun.run(code: stop.code, ctx: ctx, now: now, client: client)
            }
        }
        #expect(transport.sendCount == 0)
        #expect(out.stdout.contains("Always allowed") == false)
    }

    @Test func takeBackNamesTheExactArgument() {
        #expect(AlwaysAllowCLI.takeBack(command: "rm -rf ~/.cache/pnpm") == "rv allowlist remove 'rm -rf ~/.cache/pnpm'")
        #expect(AlwaysAllowCLI.takeBack(command: "it's") == "rv allowlist remove 'it'\\''s'")
        #expect(AlwaysAllowCLI.takeBack(command: nil) == "rv allowlist list")
        #expect(AlwaysAllowCLI.takeBack(command: "curl -H 'Authorization: Bearer sk_live_abcdefghijklmnop1234' x")
            == "rv allowlist list")
    }

    @Test func helpShowsTheAlwaysRow() {
        let rows = HelpCatalog.allowOnce.sections.flatMap(\.rows).map(\.name)
        #expect(rows.contains("rv unlock <code> --always"))
        #expect(rows.contains("--always"))
    }
}
