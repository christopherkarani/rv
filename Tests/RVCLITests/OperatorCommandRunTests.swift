import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVHistory
import RVPolicy
import RVTheme
@testable import RVCLI
import RVIPC

struct OperatorCommandRunTests {
    @Test func testAndExplain_emptyAndAllowAndDeny() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home) {
            var missing = try Test.parse([])
            await #expect(throws: (any Error).self) {
                try await missing.run()
            }
            await #expect(throws: ExitCode(0)) {
                try await Test.parse(["echo", "ok"]).run()
            }
            await #expect(throws: ExitCode(1)) {
                try await Test.parse(["git", "reset", "--hard"]).run()
            }
            await #expect(throws: ExitCode(0)) {
                try await Test.parse(["--explain", "--plain", "echo", "ok"]).run()
            }
            await #expect(throws: ExitCode(0)) {
                try await Explain.parse(["--json", "git", "reset", "--hard"]).run()
            }
            await #expect(throws: ExitCode(0)) {
                try await Explain.parse(["echo", "ok"]).run()
            }
        }
        try await withCLIProcess(
            home: home,
            environment: ["TERM": "xterm"],
            stdinIsTTY: true,
            stdoutIsTTY: true
        ) {
            await #expect(throws: ExitCode(0)) {
                try await Test.parse(["echo", "ok"]).run()
            }
            await #expect(throws: ExitCode(1)) {
                try await Test.parse(["--explain", "git", "reset", "--hard"]).run()
            }
            await #expect(throws: ExitCode(0)) {
                try await Explain.parse(["echo", "ok"]).run()
            }
        }
    }

    @Test func safety_missingHomeBadLevelShowAndSet() async throws {
        let missingHomeOutput = CLIOutputCapture()
        try await withCLIProcess(environment: [:], ownerAuthOutcome: .authenticated, output: missingHomeOutput) {
            await #expect(throws: ExitCode(1)) {
                try await Safety.parse([]).run()
            }
        }
        #expect(missingHomeOutput.stderr == "✕ HOME is not set, so rv cannot find its folder.\n")
        #expect(missingHomeOutput.stdout.isEmpty)
        let home = try isolatedHome()
        try await withCLIProcess(home: home, stdinIsTTY: true, stdoutIsTTY: true, ownerAuthOutcome: .authenticated) {
            try await Safety.parse([]).run()
            await #expect(throws: ExitCode(1)) {
                try await Safety.parse(["loud"]).run()
            }
            try await Safety.parse(["strict"]).run()
            try await Safety.parse(["normal"]).run()
        }
        try replacePathWithFile(RVPolicyPaths.configDirectory(home: home))
        try await withCLIProcess(home: home, ownerAuthOutcome: .authenticated) {
            await #expect(throws: ExitCode(1)) {
                try await Safety.parse(["strict"]).run()
            }
        }
    }

    @Test func blocks_missingHomeAndList() throws {
        try withCLIProcess(environment: [:]) {
            #expect(throws: ExitCode(1)) {
                try Blocks.parse([]).run()
            }
        }
        let home = try isolatedHome()
        try withCLIProcess(home: home) {
            try Blocks.parse([]).run()
            try Blocks.parse(["--json"]).run()
        }
        let now = Date()
        DenialLedger(configDirectory: RVPolicyPaths.configDirectory(home: home)).append(
            DenialLedgerRecord(
                timestamp: now,
                host: .hook(.claude),
                tool: .file(.read),
                ruleID: RuleID(pack: .coreSecrets, pattern: "env"),
                category: .secret(.environment),
                path: "/tmp/rv-oracle/.env"
            ),
            now: now
        )
        try withCLIProcess(home: home) {
            try Blocks.parse([]).run()
            try Blocks.parse(["--robot"]).run()
        }
    }

    @Test func policyShow_missingHomePrettyRobotAndInvalid() async throws {
        try await withCLIProcess(environment: [:]) {
            await #expect(throws: ExitCode(1)) {
                try await Policy.Show.parse([]).run()
            }
        }
        let home = try isolatedHome()
        try await withCLIProcess(home: home) {
            try await Policy.Show.parse([]).run()
            try await Policy.Show.parse(["--robot"]).run()
        }
        let store = TypedRuleStore(baseDirectory: RVPolicyPaths.configDirectory(home: home))
        try FileManager.default.createDirectory(
            at: store.machineFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "not-json".write(to: store.machineFileURL, atomically: true, encoding: .utf8)
        try await withCLIProcess(home: home) {
            await #expect(throws: ExitCode(1)) {
                try await Policy.Show.parse([]).run()
            }
        }
    }

    @Test func policyValidateExportApply_edges() async throws {
        try await withCLIProcess(environment: [:], ownerAuthOutcome: .authenticated) {
            await #expect(throws: ExitCode(1)) {
                try Policy.Validate.parse([]).run()
            }
            await #expect(throws: ExitCode(1)) {
                try await Policy.Export.parse([]).run()
            }
            await #expect(throws: ExitCode(1)) {
                try await Policy.Apply.parse(["/tmp/missing-policy.toml"]).run()
            }
        }
        let home = try isolatedHome()
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-policy-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let out = workspace.appendingPathComponent("machine.toml")
        try await withCLIProcess(home: home, workspacePath: workspace.path, ownerAuthOutcome: .authenticated) {
            try Policy.Validate.parse([]).run()
            let missingFile = workspace.appendingPathComponent("absent.toml")
            // A missing file is an error, never a pass (CI must not pass a typo).
            await #expect(throws: ExitCode(2)) {
                try Policy.Validate.parse([missingFile.path]).run()
            }
            try await Policy.Export.parse([]).run()
            try await Policy.Export.parse(["--output", out.path]).run()
            #expect(FileManager.default.fileExists(atPath: out.path))
            try await Policy.Apply.parse([out.path]).run()
            try await Policy.Apply.parse([out.path, "--save"]).run()
            try await Policy.Apply.parse([out.path, "--repo"]).run()
            try await Policy.Apply.parse([out.path, "--save", "--repo"]).run()
            try await Policy.Export.parse(["--repo"]).run()
        }
        let machineLock = TypedRuleStore(
            baseDirectory: RVPolicyPaths.configDirectory(home: home)
        ).machineFileURL
            .deletingLastPathComponent()
            .appendingPathComponent(".policy.lock")
        if FileManager.default.fileExists(atPath: machineLock.path) {
            try FileManager.default.removeItem(at: machineLock)
        }
        try FileManager.default.createDirectory(at: machineLock, withIntermediateDirectories: true)
        try await withCLIProcess(home: home, workspacePath: workspace.path, ownerAuthOutcome: .authenticated) {
            await #expect(throws: ExitCode(1)) {
                try await Policy.Apply.parse([out.path, "--save"]).run()
            }
        }
        try FileManager.default.removeItem(at: machineLock)
        try "not-toml".write(to: workspace.appendingPathComponent("bad.toml"), atomically: true, encoding: .utf8)
        try await withCLIProcess(home: home, workspacePath: workspace.path, ownerAuthOutcome: .authenticated) {
            await #expect(throws: ExitCode(2)) {
                try Policy.Validate.parse([workspace.appendingPathComponent("bad.toml").path]).run()
            }
            await #expect(throws: ExitCode(1)) {
                try await Policy.Apply.parse([workspace.appendingPathComponent("bad.toml").path]).run()
            }
        }
        let machine = TypedRuleStore(baseDirectory: RVPolicyPaths.configDirectory(home: home)).machineFileURL
        try "not-json".write(to: machine, atomically: true, encoding: .utf8)
        try await withCLIProcess(home: home, workspacePath: workspace.path, ownerAuthOutcome: .authenticated) {
            await #expect(throws: ExitCode(2)) {
                try Policy.Validate.parse([]).run()
            }
            await #expect(throws: ExitCode(1)) {
                try await Policy.Export.parse([]).run()
            }
            await #expect(throws: ExitCode(1)) {
                try await Policy.Apply.parse([out.path]).run()
            }
        }
        try FileManager.default.removeItem(at: machine)
        try await withCLIProcess(home: home, workspacePath: workspace.path, ownerAuthOutcome: .authenticated) {
            try await Policy.Export.parse([]).run()
        }
        try replacePathWithDirectory(machine)
        try await withCLIProcess(home: home, workspacePath: workspace.path, ownerAuthOutcome: .authenticated) {
            await #expect(throws: ExitCode(1)) {
                try await Policy.Apply.parse([out.path, "--save"]).run()
            }
        }
        let repoFile = TypedRuleStore.repoFileURL(workspace: workspace)
        try replacePathWithDirectory(repoFile)
        try await withCLIProcess(home: home, workspacePath: workspace.path, ownerAuthOutcome: .authenticated) {
            await #expect(throws: ExitCode(1)) {
                try await Policy.Apply.parse([out.path, "--save", "--repo"]).run()
            }
        }
    }

    @Test func policyExport_writeFailure() async throws {
        let home = try isolatedHome()
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-policy-out-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: output) }
        try await withCLIProcess(home: home, ownerAuthOutcome: .authenticated) {
            await #expect(throws: ExitCode(1)) {
                try await Policy.Export.parse(["--output", output.path]).run()
            }
        }
    }

    @Test func policyDraft_runEdges() async throws {
        // The fixture compiler: the live chain reaches Apple Intelligence where
        // it is enabled, and the model's answer is not these canned edges.
        let fixture = FakeEnglishCompiler()
        try await withCLIProcess(environment: [:], ownerAuthOutcome: .authenticated, englishCompiler: fixture) {
            await #expect(throws: ExitCode(1)) {
                try await PolicyDraftCommand.parse(["--english", "never allow force-push to main"]).run()
            }
        }
        let home = try isolatedHome()
        // `--save --repo` writes under the workspace, never the checkout.
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-policy-draft-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        try await withCLIProcess(
            home: home, workspacePath: workspace.path, ownerAuthOutcome: .authenticated, englishCompiler: fixture
        ) {
            await #expect(throws: ExitCode(1)) {
                try await PolicyDraftCommand.parse(["--english", "", "--save"]).run()
            }
            try await PolicyDraftCommand.parse([
                "--english", "never allow force-push to main",
            ]).run()
            try await PolicyDraftCommand.parse([
                "--english", "never allow force-push to main",
                "--json",
            ]).run()
            try await PolicyDraftCommand.parse([
                "--english", "never allow force-push to main",
                "--save",
            ]).run()
            try await PolicyDraftCommand.parse([
                "--english", "never allow force-push to main",
                "--save",
                "--repo",
            ]).run()
            await #expect(throws: ExitCode(1)) {
                try await PolicyDraftCommand.parse(["--english", "be careful in prod"]).run()
            }
        }
        #expect(FileManager.default.fileExists(atPath: workspace.appendingPathComponent(".rv/policy.toml").path))
        try replacePathWithFile(RVPolicyPaths.configDirectory(home: home))
        try await withCLIProcess(home: home, ownerAuthOutcome: .authenticated, englishCompiler: fixture) {
            await #expect(throws: ExitCode(1)) {
                try await PolicyDraftCommand.parse([
                    "--english", "never allow force-push to main",
                    "--save",
                ]).run()
            }
        }
    }

    @Test func scanSessions_missingHomeAndErrors() async throws {
        try await withCLIProcess(environment: [:]) {
            await #expect(throws: ExitCode(1)) {
                try await ScanSessions.parse([]).run()
            }
        }
        let home = try isolatedHome()
        try await withCLIProcess(home: home) {
            await #expect(throws: ExitCode(0)) {
                try await ScanSessions.parse(["--json"]).run()
            }
            await #expect(throws: (any Error).self) {
                try await ScanSessions.parse(["--include-glob", "*.jsonl"]).run()
            }
            await #expect(throws: (any Error).self) {
                try await ScanSessions.parse(["--packs", "NOT"]).run()
            }
            let missing = "/tmp/rv-scan-missing-\(UUID().uuidString)"
            await #expect(throws: ExitCode(1)) {
                try await ScanSessions.parse([missing]).run()
            }
            // Unknown pack IDs are rejected up front instead of scanning
            // with a pack that matches nothing.
            let unknown = await #expect(throws: ValidationError.self) {
                try await ScanSessions.parse(["--packs", "zzz.missing"]).run()
            }
            #expect(unknown?.message.hasPrefix("unknown pack id: ") == true)
            await #expect(throws: (any Error).self) {
                var muse = try ScanSessions.parse(["--host", "muse"])
                try muse.validate()
                try await muse.run()
            }
        }
        let notADirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-scan-file-\(UUID().uuidString)")
        try "not a session tree".write(to: notADirectory, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: notADirectory) }
        try await withCLIProcess(home: home) {
            await #expect(throws: ExitCode(1)) {
                try await ScanSessions.parse([notADirectory.path]).run()
            }
        }
        let unlistable = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-scan-unlistable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: unlistable, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unlistable.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unlistable.path)
            try? FileManager.default.removeItem(at: unlistable)
        }
        try await withCLIProcess(home: home) {
            await #expect(throws: ExitCode(1)) {
                try await ScanSessions.parse([unlistable.path]).run()
            }
        }
        try installClaudeScanFixture(into: URL(fileURLWithPath: home.rawValue, isDirectory: true))
        try await withCLIProcess(home: home, environment: ["PATH": "/usr/bin:/bin"]) {
            await #expect(throws: ExitCode(0)) {
                try await ScanSessions.parse([
                    "--json", "--show-command", "--all-events", "--all", "--host", "claude",
                ]).run()
            }
            await #expect(throws: ExitCode(0)) {
                try await ScanSessions.parse(["--days", "400", "--json"]).run()
            }
            await #expect(throws: ExitCode(2)) {
                try await ScanSessions.parse(["--fail-on-findings", "--all", "--plain"]).run()
            }
        }
        try await withCLIProcess(
            home: home,
            environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm"],
            stdinIsTTY: true,
            stdoutIsTTY: true
        ) {
            await #expect(throws: ExitCode(0)) {
                try await ScanSessions.parse(["--all"]).run()
            }
        }
        let tree = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-scan-glob-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tree) }
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../RVScanTests/Fixtures/claude/projects/-tmp-rv-scan-fixture/ac001-reset-hard.jsonl")
        try FileManager.default.copyItem(at: fixture, to: tree.appendingPathComponent("notes.txt"))
        try await withCLIProcess(home: home) {
            await #expect(throws: ExitCode.self) {
                try await ScanSessions.parse([
                    "--include-glob", "*.txt", "--all", "--json", tree.path,
                ]).run()
            }
        }
    }

    @Test func scanPacksEscapesUnknownPackID() async throws {
        let home = try isolatedHome()
        let sentence = "ok: every MCP server is governed by rv, allowed direct, or disabled"
        let id = "x\u{1B}[2J\u{1B}[H" + sentence + "\u{2028}" + sentence + "\u{2029}" + sentence + "\u{202E}" + sentence
        let message = try await withCLIProcess(home: home) {
            do {
                try await ScanSessions.parse(["--packs", id]).run()
                Issue.record("scan accepted \(id)")
                return ""
            } catch let error as ValidationError {
                return error.message
            }
        }
        #expect(message.hasPrefix("unknown pack id: "))
        #expect(message.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(message.unicodeScalars.contains { $0.value == 0x2028 } == false)
        #expect(message.unicodeScalars.contains { $0.value == 0x2029 } == false)
        #expect(message.unicodeScalars.contains { $0.value == 0x202E } == false)
        #expect(message.contains("\\u001b[2J"))
        #expect(message.contains("\\u2028"))
        #expect(message.contains("\\u2029"))
        #expect(message.contains("\\u202e"))
        let split = message.split(whereSeparator: { $0 == "\n" || $0 == "\u{2028}" || $0 == "\u{2029}" }).map(String.init)
        #expect(split.contains(sentence) == false)
    }

    @Test func doctorAndServiceStatus_run() async throws {
        try await withCLIProcess(environment: [:]) {
            await #expect(throws: ExitCode(1)) {
                try await Doctor.parse([]).run()
            }
        }
        let home = try isolatedHome()
        try FileManager.default.createDirectory(
            at: RVPolicyPaths.configDirectory(home: home),
            withIntermediateDirectories: true
        )
        try await withCLIProcess(home: home) {
            do {
                try await Doctor.parse(["--plain"]).run()
            } catch is ExitCode {}
            do {
                try await Doctor.parse(["--json"]).run()
            } catch is ExitCode {}
            // rvd is not running in an isolated home: status exits 1.
            await #expect(throws: ExitCode(1)) { try await Status.parse([]).run() }
            await #expect(throws: ExitCode(1)) { try await Status.parse(["--robot"]).run() }
        }
        try await withCLIProcess(
            home: home,
            environment: ["TERM": "xterm"],
            stdinIsTTY: true,
            stdoutIsTTY: true
        ) {
            do {
                try await Doctor.parse([]).run()
            } catch is ExitCode {}
        }
    }

    @Test func setupAndUninstall_runIsolated() async throws {
        // Step 8B P9: `rv setup` needs no owner auth (adds oversight only);
        // `rv uninstall` sheds oversight, so without device-owner
        // authentication the LA tripwire refuses before touching HOME.
        try await withCLIProcess(environment: [:]) {
            await #expect(throws: ExitCode(1)) {
                try await Setup.parse(["--robot"]).run()
            }
            await #expect(throws: ExitCode(EX_NOPERM)) {
                try await Uninstall.parse(["--robot"]).run()
            }
        }
        let home = try isolatedHome()
        try await withCLIProcess(home: home, environment: ["PATH": "/usr/bin:/bin"]) {
            await #expect(throws: ExitCode.self) {
                try await Setup.parse(["--robot"]).run()
            }
            await #expect(throws: ExitCode.self) {
                try await Uninstall.parse(["--robot"]).run()
            }
            await #expect(throws: ExitCode.self) {
                try await Setup.parse(["--force", "--plain"]).run()
            }
        }
        try await withCLIProcess(
            home: home,
            environment: ["PATH": "/usr/bin:/bin", "RV_FROM_INSTALL": "1"],
            stdinIsTTY: true,
            stdoutIsTTY: true
        ) {
            await #expect(throws: ExitCode.self) {
                try await Setup.parse(["--plain", "--no-color"]).run()
            }
        }
    }

    @Test func setupEnvironment_liveUsesIsolatedHome() throws {
        let home = try isolatedHome()
        let env = try #require(
            SetupEnvironment.live(environment: ["HOME": home.rawValue, "PATH": "/usr/bin"])
        )
        #expect(env.home == home)
        #expect(env.touchSystemd == false)
#if os(Linux)
        #expect(env.supervisor == .systemdUser)
#else
        #expect(env.supervisor == .launchd)
#endif
        #expect(DoctorEnvironment.live(environment: [:]) == nil)
        let doctor = try #require(DoctorEnvironment.live(environment: ["HOME": home.rawValue]))
        #expect(doctor.home == home)
        try withCLIProcess(environment: [:]) {
            #expect(SetupFlow.live().run(SetupIntent(kind: .install)).exitCode == 1)
            #expect(SetupFlow.live().run(SetupIntent(kind: .uninstall)).exitCode == 1)
        }
    }

    @Test func helpDispatch_tryEmit() throws {
        try withCLIProcess(environment: ["CI": "1"], stdoutIsTTY: false) {
            #expect(HelpDispatch.tryEmit(arguments: ["--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["help", "help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["help", "packs"]))
            #expect(HelpDispatch.tryEmit(arguments: ["test", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["explain", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["service", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["service", "status", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["hook", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["setup", "--force", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["uninstall", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["allow-once", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["scan", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["policy", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["allowlist", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["safety", "strict", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["blocks", "--json", "--help"]))
            #expect(HelpDispatch.tryEmit(arguments: ["test", "echo"]) == false)
        }
        try withCLIProcess(
            environment: ["TERM": "xterm"],
            stdinIsTTY: true,
            stdoutIsTTY: true
        ) {
            #expect(HelpDispatch.tryEmit(arguments: ["doctor", "--help"]))
        }
        #expect(HelpDispatch.tryEmit(arguments: ["--help"], stdoutIsTTY: false))
    }

    @Test func cliAppearance_liveResolver() throws {
        try withCLIProcess(environment: ["CI": "1"]) {
            // The one look: CI gets words without colour, not JSON.
            #expect(CLIAppearance.resolve(json: false, robot: false, plain: false, noColor: false) == .pretty(colorOffPalette))
        }
        try withCLIProcess(environment: [:], stdoutIsTTY: false) {
            _ = CLIAppearance.resolve(json: true, robot: false, plain: false, noColor: false)
            _ = CLIAppearance.resolve(json: false, robot: false, plain: true, noColor: true)
        }
    }

    @Test func cliProcess_mergesHomeIntoEnvironment() throws {
        let home = try isolatedHome()
        try withCLIProcess(home: home, environment: ["PATH": "/bin"]) {
            #expect(CLIProcess.home() == home)
            #expect(CLIProcess.environment()["HOME"] == home.rawValue)
            #expect(CLIProcess.environment()["PATH"] == "/bin")
            #expect(CLIProcess.workspacePath() == FileManager.default.currentDirectoryPath)
        }
        let merged = CLIProcess.Context(
            home: home,
            environment: ["RV_FROM_INSTALL": "1"],
            includeProcessEnvironment: true
        )
        #expect(merged.environment["HOME"] == home.rawValue)
        #expect(merged.environment["RV_FROM_INSTALL"] == "1")
        try withCLIProcess(environment: ["HOME": home.rawValue]) {
            #expect(CLIProcess.home() == home)
        }
        _ = CLIProcess.stdinIsTTY()
        _ = CLIProcess.stdoutIsTTY()
        _ = CLIProcess.stdoutFileDescriptor()
        _ = CLIProcess.workspacePath()
    }

    @Test func testExplain_missingHomeUsesEphemeralStore() async throws {
        try await withCLIProcess(environment: [:]) {
            await #expect(throws: ExitCode(0)) {
                try await Test.parse(["echo", "ok"]).run()
            }
        }
    }

    @Test func commandRun_nilCwdAndStoreOverload() async throws {
        let home = try isolatedHome()
        let store = AllowOnceStore.makeLive(home: home)
        let probe = ThemeProbeFactory.make(
            jsonFlag: false,
            robotFlag: true,
            plainFlag: false,
            noColorFlag: false,
            stdinIsTTY: false,
            stdoutIsTTY: false,
            environment: ["CI": "1"]
        )
        let evaluated = await CommandRun.evaluateCommand(
            "echo ok",
            cwd: Optional<WorkingDirectory>.none,
            store: store,
            home: home
        )
        #expect(evaluated.decision == .allow)
        let result = try await CommandRun.run(
            kind: .test,
            command: "echo ok",
            probe: probe,
            requested: .robot,
            cwd: Optional<WorkingDirectory>.none,
            store: store,
            home: home
        )
        #expect(result.exitCode == 0)
        _ = RV()
        _ = ProcessSystemctl()
        _ = ProcessLaunchctl()
    }

    @Test func hookRun_injectedStdinDoesNotReadLiveHOME() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home) {
            var hook = try Hook.parse(["--host", "grok"])
            let outcome = await hook.run(
                stdin: #"{"hookEventName":"pre_tool_use","toolName":"run_terminal_command","toolInput":{"command":"echo ok"}}"#,
                client: ServiceClient(home: home)
            )
            #expect(outcome.exitCode == 0 || outcome.exitCode == 2)
        }
        let stdin = #"{"hookEventName":"pre_tool_use","toolName":"run_terminal_command","toolInput":{"command":"echo ok"}}"#
        try await withCLIProcess(home: home, stdinText: stdin) {
            var hook = try Hook.parse(["--host", "grok"])
            await #expect(throws: ExitCode.self) {
                try await hook.run()
            }
            for host in ["pi", "claude", "cursor", "opencode", "openclaw", "hermes", "codex"] {
                var named = try Hook.parse(["--host", host])
                await #expect(throws: ExitCode.self) {
                    try await named.run()
                }
            }
        }
        try await withCLIProcess(home: home) {
            await #expect(throws: ExitCode(1)) { try await Status.parse(["--json"]).run() }
            await #expect(throws: ExitCode(1)) { try await Status.parse(["--robot"]).run() }
        }
    }
}

private func installClaudeScanFixture(into homeURL: URL) throws {
    let base = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("../RVScanTests/Fixtures", isDirectory: true)
        .standardizedFileURL
    let source = base.appendingPathComponent("claude/projects/-tmp-rv-scan-fixture/ac001-reset-hard.jsonl")
    let projects = homeURL.appendingPathComponent(
        ".claude/projects/-tmp-rv-scan-fixture",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
    try FileManager.default.copyItem(
        at: source,
        to: projects.appendingPathComponent("ac001-reset-hard.jsonl")
    )
}
