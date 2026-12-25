import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVPacks
import RVPolicy
import RVPresentation
import RVService
@testable import RVCLI
import RVIPC

/// An organization policy directory turns `rv observe on` off.
let noPolicyInstalled = FileManager.default.fileExists(atPath: ManagedPolicyLocation.installedDirectory) == false

/// Owner-only, as rv writes it: a config others can write never turns
/// observe on.
func writeGuardConfig(_ home: HomeDirectory, _ json: String) throws {
    let directory = RVPolicyPaths.configDirectory(home: home)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("config.json")
    try Data(json.utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
}

/// G6: `rv protect <tool>` adds protection with no owner check and offers
/// the undo; `rv protect <tool> off` always needs the owner.
@Suite("rv protect")
struct ProtectCommandTests {
    /// rvd stands in: it stops a command only with `pack` on.
    static func rvdStops(_ pack: String) -> @Sendable (String) -> ProtectProbeAnswer {
        { _ in .stopped(rule: RuleID(pack: PackID(unchecked: pack), pattern: "test")) }
    }

    /// The screen's words with every `[0.4s]` timing dropped.
    static func untimed(_ text: String) -> String {
        // A time shows only for work of 100 ms or more, so a test cannot
        // count on one: drop it, with the space before it.
        plain(text).replacingOccurrences(of: #" ?\[[0-9]+(\.[0-9])?m?s\]"#, with: "", options: .regularExpression)
    }

    /// Without colour: a terminal context paints in rv ink.
    static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
    }

    /// The one look: the steps fold into `✓ Redis is protected  3 steps`
    /// (without motion they stay, and the summary follows), then the undo,
    /// the owner's to type.
    static let redisSteps = """

    ✓ Turned on Redis 13 checks
      covers Valkey too
    ✓ rvd is using it
    ✓ Stopped a test redis-cli FLUSHALL before it ran
    ✓ Redis is protected  3 steps
      redis-cli FLUSHALL, redis-cli DEBUG SEGFAULT and redis CONFIG SET dir /tmp now stop

    > Undo it: rv protect redis off · you, with Touch ID

    """

    static let redisOn = "rv protect\n" + redisSteps

    @Test func protect_addsWithoutTheOwner_provesIt_andOffersUndo() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, protectProbe: Self.rvdStops("database.redis"), output: capture) {
            try await Protect.parse(["redis"]).run()
        }
        #expect(Self.untimed(capture.stdout) == Self.redisOn)
        #expect(capture.stderr.isEmpty)
        #expect(try PacksFacade.effectiveIDs(home: home).contains(PackID(rawValue: "database.redis")))
    }

    /// Fail closed: rvd not answering is never ✓ done.
    @Test func protect_rvdNotAnswering_isNotDone() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) {
            try await Protect.parse(["redis"]).run()
        }
        #expect(Self.untimed(capture.stdout) == """
        rv protect

        ✓ Turned on Redis 13 checks
          covers Valkey too
        ◐ rvd isn't answering, so nothing is checked yet
          Redis is saved and starts the moment rvd is back.

        > Find out why: rv doctor

        """)
        #expect(capture.stdout.contains("is protected") == false)
    }

    /// Fail closed: rvd answering without the pack's stop is ✕, exit 1.
    @Test func protect_rvdLetsTheTestThrough_isAStop() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, protectProbe: { _ in .runs }, output: capture) {
            let command = try Protect.parse(["redis"])
            await #expect(throws: ExitCode(1)) { try await command.run() }
        }
        #expect(capture.stdout.contains("✕ rvd let a test redis-cli FLUSHALL through"))
        #expect(capture.stdout.contains("is protected") == false)
        #expect(capture.stdout.contains("✓ rvd is using it") == false)
    }

    /// `rv observe on` is `guard.observe`, not `guard.mode`: nothing stops,
    /// so no screen may say it does.
    @Test(.enabled(if: noPolicyInstalled)) func whileObservingEverything_protectNeverSaysItStops() async throws {
        let home = try isolatedHome()
        try writeGuardConfig(home, #"{"guard":{"observe":"all"}}"#)
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, protectProbe: Self.rvdStops("database.redis"), output: capture) {
            try await Protect.parse(["redis"]).run()
        }
        #expect(capture.stdout.contains("rv would stop a test redis-cli FLUSHALL (observe mode logs it instead)"), "\(capture.stdout)")
        #expect(capture.stdout.contains("now stop") == false, "\(capture.stdout)")
        let overview = CLIOutputCapture()
        try await withCLIProcess(home: home, output: overview) { try await Protect.parse([]).run() }
        #expect(overview.stdout.contains("◐ Observe mode: nothing stops"), "\(overview.stdout)")
        #expect(try ProtectView.overview(home: home, onPath: { _ in false }).observing)
    }

    /// `guard.mode = observe`: rvd's own answer to a test is "it runs", so
    /// the screen can't call that rvd ignoring the pack.
    @Test(.enabled(if: noPolicyInstalled)) func whileTheMachineObserves_aTestThatRunsIsNotAFault() async throws {
        let home = try isolatedHome()
        try writeGuardConfig(home, #"{"guard":{"mode":"observe"}}"#)
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, protectProbe: { _ in .runs }, output: capture) {
            try await Protect.parse(["redis"]).run()
        }
        #expect(capture.stdout.contains("✕") == false, "\(capture.stdout)")
        #expect(capture.stdout.contains("◐ rv is observing, so a test stop runs"), "\(capture.stdout)")
    }

    /// Two names for one pack (`terraform`, `tofu`): the undo names the
    /// one typed, never the other.
    @Test func protect_undoNamesTheToolTyped() async throws {
        for word in ["terraform", "tofu"] {
            let home = try isolatedHome()
            let capture = CLIOutputCapture()
            try await withCLIProcess(
                home: home, protectProbe: Self.rvdStops("infrastructure.terraform"), output: capture
            ) { try await Protect.parse([word]).run() }
            #expect(capture.stdout.hasSuffix("> Undo it: rv protect \(word) off · you, with Touch ID\n"), "\(word): \(capture.stdout)")
        }
        let tools = try ProtectTools.bundled()
        guard case .nearest(let near) = tools.resolve("terrafrom") else {
            Issue.record("terrafrom got no suggestion")
            return
        }
        #expect(near.tool == "terraform")
    }

    @Test func protect_again_saysAlreadyProtected() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home) { try await Protect.parse(["terraform"]).run() }
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) { try await Protect.parse(["Terraform"]).run() }
        #expect(capture.stdout.hasPrefix("rv protect\n\n✓ Terraform is already protected\n\n  Stops agents from\n  ✕ terraform destroy"), "\(capture.stdout)")
        #expect(capture.stdout.contains("  + 4 more: rv protect terraform --details\n"))
        #expect(capture.stdout.hasSuffix("\n> Turn it off: rv protect terraform off · you, with Touch ID\n"))
    }

    @Test func protect_off_needsTheOwner_andChangesNothingWithout() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home) { try await Protect.parse(["redis"]).run() }
        let before = try Data(contentsOf: PacksConfigStore.configURL(home: home))
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, stdinIsTTY: true, stdoutIsTTY: true, output: capture) {
            let off = try Protect.parse(["redis", "off"])
            await #expect(throws: ExitCode(EX_NOPERM)) { try await off.run() }
        }
        #expect(capture.stderr.contains("needs owner authentication"))
        #expect(try Data(contentsOf: PacksConfigStore.configURL(home: home)) == before)
        #expect(try PacksFacade.effectiveIDs(home: home).contains(PackID(unchecked: "database.redis")))
    }

    @Test func protect_off_withTheOwner_turnsItOff() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home) { try await Protect.parse(["redis"]).run() }
        let capture = CLIOutputCapture()
        try await withCLIProcess(
            home: home, stdinIsTTY: true, stdoutIsTTY: true, ownerAuthOutcome: .authenticated, output: capture
        ) {
            try await Protect.parse(["redis", "off"]).run()
        }
        #if canImport(LocalAuthentication)
        let approved = "✓ Approved with Touch ID\n"
        #else
        let approved = ""
        #endif
        #expect(Self.untimed(capture.stdout) == """
         rv   protect

          Agents will be able to run redis-cli FLUSHALL, redis-cli DEBUG SEGFAULT and 11 more.

        \(approved)✓ rv stopped checking Redis

        ◆ Redis is not protected

        > Turn it back on: rv protect redis

        """, "\(capture.stdout)")
        #expect(try PacksFacade.effectiveIDs(home: home).contains(PackID(rawValue: "database.redis")) == false)
    }

    /// An agent or a script never takes protection off, and in free rv
    /// files no request either: a plain stop with the owner's command.
    @Test func protect_off_fromAnAgent_isAPlainStop() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home) { try await Protect.parse(["redis"]).run() }
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) {
            let off = try Protect.parse(["redis", "off"])
            await #expect(throws: ExitCode(EX_NOPERM)) { try await off.run() }
        }
        #expect(capture.stderr == """
        ✕ Only you can turn protection off. Nothing changed.

          Type it yourself:
            rv protect redis off

        """)
        #expect(try PacksFacade.effectiveIDs(home: home).contains(PackID(rawValue: "database.redis")))
    }

    @Test func bare_showsWhatIsProtected_inToolNames() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home) { try await Protect.parse(["redis"]).run() }
        let bin = URL(fileURLWithPath: home.rawValue).appendingPathComponent("bin")
        try writeExecutableScript(at: bin.appendingPathComponent("terraform"), source: "#!/bin/sh\n")
        try writeExecutableScript(at: bin.appendingPathComponent("gh"), source: "#!/bin/sh\n")
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, environment: ["PATH": bin.path], output: capture) {
            try await Protect.parse([]).run()
        }
        #expect(capture.stdout == """
        rv protect · on · protecting 4 tools

          On from the start
          ✓ Files    rm -rf, find -delete, unlink, truncate   27 checks
          ✓ Git      reset --hard, push --force, clean -f     12 checks
          ✓ Disks    dd, mkfs, diskutil erase, wipefs         55 checks

          You added
          ✓ Redis    FLUSHALL, FLUSHDB, DEBUG, SHUTDOWN       13 checks

          On this Mac, not protected yet
          ○ Terraform  ○ GitHub

        > Protect one: rv protect terraform

        """)
        #expect(capture.stdout.contains("database.") == false)
    }

    @Test func bare_saysWhichConfigLinesAreSkipped_andAConfigItCantRead() async throws {
        let home = try isolatedHome()
        let config = URL(fileURLWithPath: home.rawValue).appendingPathComponent(".config/rv/config.toml")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "[packs]\nbogus = 3\n".write(to: config, atomically: true, encoding: .utf8)
        let skipped = CLIOutputCapture()
        try await withCLIProcess(home: home, output: skipped) { try await Packs.List.parse([]).run() }
        #expect(skipped.stdout.contains("◐ 1 line in ~/.config/rv/config.toml is skipped\n"))
        #expect(skipped.stdout.contains("unknown key bogus in [packs]"))

        // A config.toml that is not a file stands in for one rv can't read.
        try FileManager.default.removeItem(at: config)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        let unreadable = CLIOutputCapture()
        try await withCLIProcess(home: home, output: unreadable) { try await Packs.List.parse([]).run() }
        #expect(unreadable.stdout.contains(
            "✕ rv can't read ~/.config/rv/config.toml, so every tool it knows is protected\n"
            + "  until you fix or remove that file\n"))
    }

    @Test func all_isOneScreen_byKind_withNoIDs() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) {
            try await Protect.parse(["--all"]).run()
        }
        let lines = capture.stdout.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count < 60, "\(lines.count) lines")
        #expect(capture.stdout.contains("  Your Mac        ✓ Files  ✓ Git  ✓ Disks"))
        #expect(capture.stdout.contains("○ PostgreSQL"))
        #expect(capture.stdout.contains("core.") == false && capture.stdout.contains("Legend") == false)
        #expect(lines.allSatisfy { $0.count <= 80 })
    }

    @Test func protect_off_whenOff_asksNobody() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) {
            try await Protect.parse(["redis", "off"]).run()
        }
        #expect(capture.stdout == "\n○ Redis isn't protected. Nothing to do.\n")
    }

    @Test func typo_scriptGetsTheNearestName_andNothingChanges() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) {
            let command = try Protect.parse(["reddis"])
            await #expect(throws: ExitCode(1)) { try await command.run() }
        }
        #expect(capture.stderr == "✕ rv doesn't have a tool called reddis. Did you mean Redis?\n\n    rv protect redis\n")
        #expect(PacksConfigStore.isAbsent(home: home))
    }

    @Test func typo_atATerminal_enterAccepts() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(
            home: home, stdinIsTTY: true, stdoutIsTTY: true, stdinText: "\n",
            protectProbe: Self.rvdStops("database.redis"), output: capture
        ) {
            try await Protect.parse(["reddis"]).run()
        }
        #expect(Self.untimed(capture.stdout) == "? Did you mean Redis? (Y/n)  rv   protect\n" + Self.redisSteps)
    }

    @Test func typo_atATerminal_noDeclines() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home, stdinIsTTY: true, stdoutIsTTY: true, stdinText: "n\n") {
            let command = try Protect.parse(["reddis"])
            await #expect(throws: ExitCode(1)) { try await command.run() }
        }
        #expect(PacksConfigStore.isAbsent(home: home))
    }

    /// End of input is no answer: the prompt's line ends first, so
    /// "Nothing changed." does not read as the answer to it.
    @Test func typo_atATerminal_endOfInputChangesNothing() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, stdinIsTTY: true, stdoutIsTTY: true, stdinText: "", output: capture) {
            let command = try Protect.parse(["reddis"])
            await #expect(throws: ExitCode(1)) { try await command.run() }
        }
        #expect(Self.plain(capture.stdout) == "? Did you mean Redis? (Y/n) \n")
        #expect(capture.stderr == "  Nothing changed.\n")
        #expect(PacksConfigStore.isAbsent(home: home))
    }

    /// A typo on the way off is never auto-corrected, even at a terminal.
    @Test func typo_off_isNeverGuessed() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, stdinIsTTY: true, stdoutIsTTY: true, stdinText: "\n", output: capture) {
            let command = try Protect.parse(["reddis", "off"])
            await #expect(throws: ExitCode(1)) { try await command.run() }
        }
        #expect(Self.plain(capture.stderr) == "✕ rv doesn't have a tool called reddis. Did you mean Redis?\n\n    rv protect redis off\n")
    }

    @Test func unknownAndMissingNames() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) {
            let unknown = try Protect.parse(["zzzzzzzz"])
            await #expect(throws: ExitCode(1)) { try await unknown.run() }
            let two = try Protect.parse(["redis", "docker"])
            await #expect(throws: ExitCode(1)) { try await two.run() }
        }
        #expect(capture.stderr == """
        ✕ rv doesn't have a tool called zzzzzzzz

          Or say what to stop:
            rv protect "never run zzzzzzzz …"

        > Every tool rv knows: rv protect --all
        ✕ Name one tool at a time

            rv protect redis
            rv protect docker

        """)
    }

    /// G6b: a tool whose name is two words is one tool, not two.
    @Test func multiWordToolNames_areOneTool() async throws {
        let expected: [[String]: String] = [
            ["docker", "compose"]: "containers.compose", ["github", "actions"]: "cicd.github_actions",
            ["gitlab", "ci"]: "cicd.gitlab_ci", ["aws", "secrets"]: "secrets.aws_secrets",
            ["Google", "Cloud"]: "cloud.gcp",
        ]
        for (words, id) in expected {
            let home = try isolatedHome()
            let capture = CLIOutputCapture()
            try await withCLIProcess(home: home, output: capture) { try await Protect.parse(words).run() }
            #expect(capture.stderr.isEmpty, "\(words)")
            #expect(try PacksFacade.effectiveIDs(home: home).contains(PackID(unchecked: id)), "\(words)")
        }
        // Off still needs the owner, and reads the joined name.
        let request = try ProtectRequest(words: ["docker", "off", "compose"])
        #expect(request.tool == "docker compose")
        #expect(request.off)
    }

    @Test func toolNames_mapToPacks() throws {
        let tools = try ProtectTools.bundled()
        let expected: [String: String] = [
            "redis": "database.redis", "terraform": "infrastructure.terraform", "docker": "containers.docker",
            "kubernetes": "kubernetes.kubectl", "kubectl": "kubernetes.kubectl", "aws": "cloud.aws",
            "postgres": "database.postgresql", "helm": "kubernetes.helm", "database.redis": "database.redis",
            "git": "core.git", "vault": "secrets.vault",
        ]
        for (word, id) in expected {
            guard case .found(let target) = tools.resolve(word) else {
                Issue.record("\(word) did not resolve")
                continue
            }
            #expect(target.packID.rawValue == id, "\(word)")
        }
        guard case .nearest(let near) = tools.resolve("terrafrom") else {
            Issue.record("terrafrom got no suggestion")
            return
        }
        #expect(near.packID.rawValue == "infrastructure.terraform")
        // Every alias names a real pack.
        let ids = Set(try PackRegistry.loadIndex().packIDs.map(\.rawValue))
        for (name, id) in PackToolNames.aliases {
            #expect(ids.contains(id), "\(name) → \(id)")
        }
    }

    /// `rv packs enable/on` share the gate: no owner check to add.
    @Test func packsEnableAndOn_needNoOwner_disableAndOffDo() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home) {
            try await Packs.Enable.parse(["database.redis"]).run()
            var on = try #require(try Packs.parseAsRoot(["on", "containers.docker"]) as? AsyncParsableCommand)
            try await on.run()
        }
        let on = Set(try PacksFacade.effectiveIDs(home: home).map(\.rawValue))
        #expect(on.isSuperset(of: ["database.redis", "containers.docker"]))
        try await withCLIProcess(home: home) {
            let disable = try Packs.Disable.parse(["database.redis"])
            await #expect(throws: ExitCode(EX_NOPERM)) { try await disable.run() }
            let off = try #require(try Packs.parseAsRoot(["off", "containers.docker"]) as? AsyncParsableCommand)
            await #expect(throws: ExitCode(EX_NOPERM)) {
                var command = off
                try await command.run()
            }
        }
        let still = Set(try PacksFacade.effectiveIDs(home: home).map(\.rawValue))
        #expect(still.isSuperset(of: ["database.redis", "containers.docker"]))
    }

    /// The no-owner enable path never turns a pack off.
    @Test func enableTightening_keepsEveryPackThatWasOn() throws {
        let home = try isolatedHome()
        let result = try PacksFacade.enableTightening(home: home, ids: ["database"])
        #expect(result.changed.isEmpty == false)
        let before = Set(try PacksFacade.effectiveIDs(home: home))
        _ = try PacksFacade.enableTightening(home: home, ids: ["database.redis"])
        #expect(Set(try PacksFacade.effectiveIDs(home: home)).isSuperset(of: before))
    }
}

/// `rv protect "<sentence>"`: `rv rule` in the same three steps as a tool;
/// the sentence with off takes it back, the owner's only.
@Suite("rv protect, a rule")
struct ProtectRuleTests {
    static func run(
        _ home: HomeDirectory, _ args: [String], terminal: Bool = false, owner: UIAuthenticationOutcome? = nil,
        probe: (@Sendable (String) -> ProtectProbeAnswer)? = nil
    ) async throws -> (stdout: String, stderr: String, exit: Int32) {
        let out = CLIOutputCapture()
        var exit: Int32 = 0
        try await withCLIProcess(
            home: home, stdinIsTTY: terminal, stdoutIsTTY: terminal, workspacePath: home.rawValue,
            ownerAuthOutcome: owner, englishCompiler: FakeEnglishCompiler(), protectProbe: probe, output: out
        ) {
            do {
                try await Protect.parse(args).run()
            } catch let code as ExitCode {
                exit = code.rawValue
            }
        }
        return (ProtectCommandTests.untimed(out.stdout), ProtectCommandTests.plain(out.stderr), exit)
    }

    static let stops: @Sendable (String) -> ProtectProbeAnswer = { _ in
        .stopped(rule: RuleID(pack: .typedGit, pattern: "force-push-main"))
    }

    @Test func anAgentsRule_readTestedSaved_endsInAnHour() async throws {
        let home = try isolatedHome()
        let result = try await Self.run(home, ["never force-push main"], probe: Self.stops)
        #expect(result.exit == 0)
        #expect(result.stdout == """
        rv protect

        ✓ Understood: stop git push --force → main
        ✓ Tested on 4 commands
            ✕ git push --force origin main            stops
            ✕ git push -f origin HEAD:main            stops
            ✓ git push --force origin feature/login   runs
            ✓ git push origin main                    runs
        ✓ Saved, rvd is using it

        ◆ Your rule is on

        > It ends on its own in an hour. To keep it: rv rule keep typed.git:force-push-main · you, with Touch ID
        > Undo: rv protect "never force-push main" off

        """)
        let rule = try #require(try RuleCommandTests.machineRules(home).first)
        #expect(rule.expiresAt != nil)
        // Bare rv protect lists it as the owner's rule.
        let view = try await Self.run(home, [])
        #expect(view.stdout.contains("rv protect · on · protecting 3 tools and 1 rule of yours"))
        #expect(view.stdout.contains("✓ \"never force-push main\""), "\(view.stdout)")
    }

    @Test func aPolicyFileWithATypo_isNamed() async throws {
        let home = try isolatedHome()
        let file = RVPolicyPaths.configDirectory(home: home).appendingPathComponent("policy.toml")
        // A first save, so the file has a history to check against.
        _ = try await Self.run(home, ["never force-push main"], probe: Self.stops)
        try Data("this is = = not toml\n".utf8).write(to: file)
        let result = try await Self.run(home, ["never force-push main"], probe: Self.stops)
        #expect(result.exit == 1)
        #expect(result.stderr.contains("policy.toml:1"), "\(result.stderr)")
        #expect(result.stderr.contains("can't be written") == false)
        #expect(result.stderr.contains("Nothing changed"))
    }

    /// Fail closed: rvd answering without the rule's stop is ✕, exit 1.
    @Test func rvdLetsTheTestThrough_isAStop() async throws {
        let home = try isolatedHome()
        let result = try await Self.run(home, ["never force-push main"], probe: { _ in .runs })
        #expect(result.exit == 1)
        #expect(result.stdout.contains("""
        ✕ rvd let a test git push --force origin main through
          Your rule is saved, but rvd isn't using it.

        > Fix it: rv doctor
        """), "\(result.stdout)")
        #expect(result.stdout.contains("Your rule is on") == false)
        #expect(try RuleCommandTests.machineRules(home).count == 1)
    }

    @Test func rvdNotAnswering_isSavedAndSaysSo() async throws {
        let home = try isolatedHome()
        let result = try await Self.run(home, ["never force-push main"])
        #expect(result.exit == 0)
        #expect(result.stdout.contains("◐ rvd isn't answering, so it starts the moment rvd is back"))
    }

    /// `rv observe on`: the rule is saved, and nothing stops yet.
    @Test(.enabled(if: noPolicyInstalled)) func whileObservingEverything_theRuleSaysNothingStops() async throws {
        let home = try isolatedHome()
        try writeGuardConfig(home, #"{"guard":{"observe":"all"}}"#)
        let result = try await Self.run(home, ["never force-push main"], probe: Self.stops)
        #expect(result.exit == 0)
        #expect(result.stdout.contains("◐ rv is observing: agents still run it, and rv log lists it"), "\(result.stdout)")
    }

    @Test func off_fromAnAgent_isAPlainStop_andKeepsTheRule() async throws {
        let home = try isolatedHome()
        _ = try await Self.run(home, ["never force-push main"])
        let result = try await Self.run(home, ["never force-push main", "off"])
        #expect(result.exit == EX_NOPERM)
        #expect(result.stderr.hasPrefix("✕ Only you can take a rule away. Nothing changed."))
        #expect(try RuleCommandTests.machineRules(home).count == 1)
    }

    @Test func off_byTheOwner_takesItBack() async throws {
        let home = try isolatedHome()
        _ = try await Self.run(home, ["never force-push main"])
        let result = try await Self.run(home, ["never force-push main", "off"], terminal: true, owner: .authenticated)
        #expect(result.exit == 0, "\(result.stderr)")
        #expect(result.stdout.contains("✓ rv stopped using your rule"))
        #expect(result.stdout.contains("◆ Your rule is off"))
        #expect(try RuleCommandTests.machineRules(home).isEmpty)
        let again = try await Self.run(home, ["never force-push main", "off"], terminal: true, owner: .authenticated)
        #expect(again.stdout.contains("○ No rule of yours says that. Nothing to do."))
    }
}
