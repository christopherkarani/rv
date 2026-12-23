import Foundation
import RVDomain
@testable import RVHooks
import Testing

/// B2 / S3: self-protection says why in plain words, names the human's
/// command, and points at that verb's help page. No rule id in the text.
struct SelfProtectionStopTests {
    private static let chris = StopVoice(owner: OwnerName(gecos: "Chris Karani"))

    private static func text(_ command: String, voice: StopVoice = chris) -> String? {
        hostDenyText(
            from: EvaluationResult(outcome: .indeterminate(.selfProtection)),
            command: ShellCommand(rawValue: command),
            voice: voice)
    }

    @Test func uninstall_saysRvProtectsItself() {
        #expect(Self.text("rv uninstall") == """
            ✕ rv stopped this · agents can't change rv's settings
              rv uninstall
              Safer  rv uninstall --help
            Don't retry it or reword it. Only Chris can run it, in their own terminal. Don't split it into steps either.
            """)
    }

    /// rv never asks the owner, in its own voice, to run a command that
    /// weakens it just because the agent picked it.
    @Test(arguments: [
        "rv uninstall", "rv setup --observe", "rv host mode claude observe", "rv pause 10m",
        "rv allowlist add git", "rv allow-once abc123", "rv packs disable core.git", "rv secrets remove K",
        "rv secrets set --force K", "rv host mode claude enforce extra",
        "rv auth github login", "rv auth login vercel", "rv login connect github", "rv auth github login --stdin",
        "rv auth github logout",
        "rv init --varlock .env.schema", "rv mcp connect linear --forget",
    ])
    func weakeningCommands_goToTheirOwnTerminal(_ command: String) throws {
        let text = try #require(Self.text(command))
        #expect(text.hasSuffix("\nDon't retry it or reword it. Only Chris can run it, in their own terminal. Don't split it into steps either."), "\(command)")
    }

    @Test(arguments: ["rv secrets set STRIPE_KEY", "rv host mode claude enforce", "rv host mode codex block"])
    func tighteningCommands_areNamedForTheOwner(_ command: String) throws {
        let text = try #require(Self.text(command))
        #expect(text.hasSuffix("\nDon't retry it or reword it. Only Chris can run it: ask them to run  \(command)."))
    }

    /// The help page is shown only when the hook door says rv allows it.
    @Test func helpPage_isVettedLikeAnySaferCommand() async throws {
        let stopped = EvaluationResult(outcome: .indeterminate(.selfProtection))
        let command = ShellCommand(rawValue: "rv uninstall")
        let refused = await Self.chris.vetted(for: stopped, command: command, cwd: nil) { _, _ in false }
        let text = hostDenyText(from: stopped, command: command, voice: refused)
        #expect(text?.contains("Safer") == false)
        let allowed = await Self.chris.vetted(for: stopped, command: command, cwd: nil) { safer, _ in
            safer.rawValue == "rv uninstall --help"
        }
        #expect(hostDenyText(from: stopped, command: command, voice: allowed)?.contains("\n  Safer  rv uninstall --help\n") == true)
    }

    /// S3: the secrets stop names the owner's exact command and lets the
    /// agent read its help.
    @Test func secretsSet_namesTheHumansCommand() {
        #expect(Self.text("rv secrets set STRIPE_KEY --gateway https://api.stripe.com") == """
            ✕ rv stopped this · agents can't change rv's settings
              rv secrets set STRIPE_KEY --gateway https://api.stripe.com
              Safer  rv secrets set --help
            Don't retry it or reword it. Only Chris can run it: ask them to run  \
            rv secrets set STRIPE_KEY --gateway https://api.stripe.com.
            """)
        let card = selfProtectionStopNotice(
            command: ShellCommand(rawValue: "rv secrets set STRIPE_KEY"), voice: Self.chris)
        #expect(card.you == "run it yourself:  rv secrets set STRIPE_KEY")
    }

    /// An agent that needs a key is told to carry on, once its person was
    /// told; nobody told, it asks them itself. Still a stop either way.
    @Test func addingAKey_isPassedOnToThePerson() async throws {
        #expect(Self.text("rv keys add stripe") == """
            ✕ rv stopped this · agents can't add keys
              rv keys add stripe
            Don't retry it or reword it. Only Chris can run it: ask them to run  rv keys add stripe.
            """)
        var told = Self.chris
        told.ownerAskedFor = "Stripe"
        let text = try #require(Self.text("rv keys add stripe", voice: told))
        #expect(text.hasSuffix("\nOnly Chris can add a key. rv has asked them for Stripe. Carry on; once it's added, your next `rv run <command>` has it."), "\(text)")
        // Anything but that one plain command keeps the usual stop.
        #expect(Self.text("rv keys remove stripe", voice: told)?.contains("rv has asked") == false)
        #expect(Self.text("rv keys add stripe; ls", voice: told)?.contains("rv has asked") == false)
    }

    /// A pipe, a script or anything that is not one plain rv invocation is
    /// not handed to the owner to paste: they run it in their own terminal.
    @Test(arguments: [
        "echo uninstall | xargs rv",
        "sh -c 'rv uninstall'",
        "rv host mode claude $MODE",
        "rv uninstall; ls",
        "RV=1 rv uninstall",
    ])
    func notAPlainInvocation_asksForTheirOwnTerminal(_ command: String) throws {
        let text = try #require(Self.text(command))
        #expect(text.hasPrefix("✕ rv stopped this · agents can't change rv's settings\n"))
        #expect(text.hasSuffix("\nDon't retry it or reword it. Only Chris can run it, in their own terminal. Don't split it into steps either."))
        #expect(text.contains("Safer") == false)
    }

    @Test func noOwnerName_saysYourUser() throws {
        let text = try #require(Self.text("rv secrets set K", voice: .plain))
        #expect(text.hasSuffix("\nDon't retry it or reword it. Only your user can run it: ask them to run  rv secrets set K."))
    }

    /// Acceptance: one instruction, no rule id, never an unlock or
    /// allow-once for the agent itself.
    @Test(arguments: [
        "rv uninstall", "rv allowlist add 'git push'", "rv allow-once abc123", "rv packs disable core.git",
        "rv unlock abc123 --always",
    ])
    func everySelfProtectionStop_hasOneWhoAndNoWayPast(_ command: String) throws {
        let text = try #require(Self.text(command))
        #expect(text.contains("rv.indeterminate") == false)
        #expect(text.components(separatedBy: "Don't retry").count == 2)
        let safer = text.split(separator: "\n").first { $0.hasPrefix("  Safer") }
        #expect(safer.map { $0.contains("allow-once") || $0.contains("unlock") } != true)
    }

    @Test func helpCommand_isTheFormSelfProtectionLetsThrough() {
        #expect(rvHelpCommand(["rv", "host", "mode", "claude", "observe"]) == "rv host mode --help")
        #expect(rvHelpCommand(["rv", "uninstall", "--force"]) == "rv uninstall --help")
        #expect(rvHelpCommand(["rv", "--force"]) == nil)
        #expect(rvHelpCommand(["rv", "Uninstall"]) == nil)
        for passthrough in [["rv", "run", "shutdown"], ["rv", "box", "claude"], ["rv", "opencode", "run"],
                            ["rv", "explain", "x"], ["rv", "test", "x"], ["rv", "allow-once", "abc123"]] {
            #expect(rvHelpCommand(passthrough) == nil, "\(passthrough)")
        }
    }

    /// Per-codec goldens (`Fixtures/self-protection/<host>.txt`): the
    /// bytes each host gets for a self-protection stop, plain and piped.
    @Test(arguments: HookHost.allCases)
    func everyCodecWritesTheGolden(_ host: HookHost) throws {
        let codec = productionHostCodec(host)
        let stops = ["rv secrets set STRIPE_KEY", "echo uninstall | xargs rv"].map { command in
            (name: command, wire: hookWire(
                from: EvaluationResult(outcome: .indeterminate(.selfProtection)),
                command: ShellCommand(rawValue: command),
                using: codec, intent: .firstCall(verdict: .deny, unlockCode: nil), voice: StopShapeGoldenTests.voice))
        }
        let actual = StopShapeGoldenTests.render(stops)
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/self-protection/\(host.rawValue).txt")
        guard let golden = try? String(contentsOf: url, encoding: .utf8) else {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try actual.write(to: url, atomically: true, encoding: .utf8)
            Issue.record("wrote a new golden for \(host); review it and run again")
            return
        }
        #expect(actual == golden, "\(host)")
        #expect(actual.contains("agents can't change rv's settings"))
    }

    /// S3: reading rv's own config dir points at the names, never the file.
    @Test func rvConfigRead_offersSecretsList() throws {
        let rule = try #require(RuleID(rawValue: "core.secrets:home-rv-config"))
        let text = hostFileDenyLine(
            path: FileToolPath(rawValue: "/Users/c/.config/rv/secrets.json"),
            deny: Deny(ruleID: rule, reason: "rv's own config holds its policy and keys."),
            voice: Self.chris)
        #expect(text.contains("\n  Safer  rv secrets list\n"))
    }

    /// rv's own advice is vetted like a pack's: refused, it is not shown.
    @Test func builtinAdvice_isVetted() async throws {
        let rule = try #require(RuleID(rawValue: "core.secrets:home-rv-config"))
        let stopped = EvaluationResult(outcome: .deny(Deny(ruleID: rule, reason: "x"), matched: nil))
        let refused = await Self.chris.vetted(for: stopped, cwd: nil) { _, _ in false }
        #expect(refused.advice(rule)?.saferCommand == nil)
        let allowed = await Self.chris.vetted(for: stopped, cwd: nil) { _, _ in true }
        #expect(allowed.advice(rule)?.saferCommand == "rv secrets list")
    }
}
