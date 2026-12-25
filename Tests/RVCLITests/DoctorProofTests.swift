import Foundation
import RVDomain
import RVHooks
import RVPresentation
import RVTestLaws
import RVService
import RVTheme
import Testing
@testable import RVCLI

/// Doctor's proof calls through the hook rv wrote, and lost-hook memory.
@Suite("Doctor proof")
struct DoctorProofTests {
    /// A home with an executable `rv` (and sibling `rv-cli`) that answers
    /// every hook call with `answer`.
    static func installRv(home: URL, answer: String) throws -> String {
        let bin = home.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let rv = bin.appendingPathComponent("rv")
        try makeExecutable(rv, contents: "#!/bin/sh\ncat >/dev/null\nprintf '%s\\n' '\(answer)'\n")
        try makeExecutable(bin.appendingPathComponent("rv-cli"))
        return rv.path
    }

    @Test func setupRemembersWiredAgentsAndUnwiringForgetsThem() throws {
        try withTempHome { home, layout, launchctl in
            let rv = try Self.installRv(home: home, answer: "{}")
            try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
            let env = env(home: home, launchctl: launchctl, rvPath: rv)
            #expect(SetupRun.setup(env).exitCode == 0)
            let record = WiredAgentsRecord(configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true))
            #expect(record.read() == [.grok])
            let mode = try #require(
                try FileManager.default.attributesOfItem(atPath: record.file.path)[.posixPermissions] as? NSNumber)
            #expect(mode.intValue & 0o777 == 0o600)

            let installations = try SetupRun.inspectInstallations(layout: layout, env: env)
            _ = try HostLifecycle.detach(
                installations: installations, env: env, layout: layout,
                files: FileOps(fileManager: .default), only: [.grok])
            #expect(record.read().isEmpty)
        }
    }

    @Test func aRememberedAgentThatVanishedIsALostHookAndSetupPutsItBack() throws {
        try withTempHome { home, layout, launchctl in
            let rv = try Self.installRv(home: home, answer: "{}")
            try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
            let env = env(home: home, launchctl: launchctl, rvPath: rv)
            #expect(SetupRun.setup(env).exitCode == 0)
            // Its whole folder goes: the agent now reads as not installed.
            try FileManager.default.removeItem(atPath: layout.grokDirectory)

            let record = WiredAgentsRecord(configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true))
            var doctor = DoctorEnvironment(
                home: testHomeDirectory(home.path), pathEntries: [], fileManager: .default, launchAgentLoaded: true)
            doctor.wiredMemory = record.read()
            let outcome = DoctorRun.run(
                environment: doctor, diagnostics: .local(ServiceFallbackDiagnostic(cause: .down, corePacksReady: true)),
                appearance: .pretty(colorOffPalette), details: false)
            #expect(outcome.stdout.contains("✕ Grok lost rv's hook"))
            #expect(outcome.repair?.service == .setup)
            #expect(outcome.exitCode == 1)

            // Without the memory the same machine reads as never set up.
            var forgetful = doctor
            forgetful.wiredMemory = []
            let quiet = DoctorRun.run(
                environment: forgetful, diagnostics: .local(ServiceFallbackDiagnostic(cause: .down, corePacksReady: true)),
                appearance: .pretty(colorOffPalette), details: false)
            #expect(quiet.stdout.contains("lost rv's hook") == false)

            // The one-yes fix: rv setup wires it again.
            #expect(SetupRun.setup(env).exitCode == 0)
            #expect(FileManager.default.fileExists(atPath: layout.grokHook))
            let snapshot = try SetupRun.inspectInstallations(layout: layout, env: env)
            #expect(snapshot.state(for: .grok) == .wired)
        }
    }

    @Test func doctorProvesThroughTheCommandRvWrote() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-proof-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try makeExecutable(home.appendingPathComponent("rvd"))
        let launchctl = RecordingLaunchctl()
        let layout = OwnedPaths(home: testHomeDirectory(home.path))
        let rv = try Self.installRv(home: home, answer: #"{"decision":"deny","reason":"rv stopped it"}"#)
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        let env = env(home: home, launchctl: launchctl, rvPath: rv)
        #expect(SetupRun.setup(env).exitCode == 0)

        let snapshot = try SetupRun.inspectInstallations(layout: layout, env: env)
        let found = DoctorHookEntrypoints.read(snapshot, paths: layout, fileManager: .default)
        #expect(found.map(\.0) == [.grok])
        guard case .shell(let command)? = found.first?.1?.invocation else {
            Issue.record("no Grok command: \(found)")
            return
        }
        #expect(command.contains(rv))
        #expect(command.hasSuffix(" hook --host grok"))

        // Off the pool: the prover's budget starts before its hook does, and
        // a full run can keep a new task off the pool longer than that.
        let executor = DedicatedTaskExecutor(label: "rv.test.doctor-proof")
        let prover = HookProver(timeout: .seconds(60), runner: HookProver.spawn(environment: ["PATH": "/usr/bin:/bin"]))
        let results = await withTaskExecutorPreference(executor) {
            await DoctorHookEntrypoints.prove(snapshot, paths: layout, fileManager: .default, prover: prover)
        }
        #expect(results.map(\.outcome) == [.proved])
        // The nonce is gone once the run is over.
        #expect(FileManager.default.fileExists(
            atPath: HookProofNonce.file(in: URL(fileURLWithPath: layout.configDirectory)).path) == false)

        // An rv that lets it through is not a proof.
        _ = try Self.installRv(home: home, answer: "")
        let allowed = await withTaskExecutorPreference(executor) {
            await DoctorHookEntrypoints.prove(snapshot, paths: layout, fileManager: .default, prover: prover)
        }
        #expect(allowed.map(\.outcome) == [.answeredAllow])
    }

    @Test func claudeCodexAndCursorCommandsAreFoundInTheirSettings() throws {
        let home = testHomeDirectory("/home/u")
        let paths = OwnedPaths(home: home)
        let claudeCommand = ClaudeSettingsMerge.hookCommand(
            rvPath: "/home/u/.local/bin/rv", interpreter: "/usr/bin/python3",
            adapterPath: ClaudeSettingsMerge.adapterPath(settingsPath: paths.claudeSettings))
        let (claudeData, _) = try ClaudeSettingsMerge.merge(
            existingData: nil, rvPath: "/home/u/.local/bin/rv", interpreter: "/usr/bin/python3",
            adapterPath: ClaudeSettingsMerge.adapterPath(settingsPath: paths.claudeSettings), force: false)
        #expect(DoctorHookEntrypoints.entrypoint(host: .claude, adapter: claudeData, paths: paths, fileManager: .default)
            == HookEntrypoint(host: .claude, invocation: .shell(claudeCommand)))

        let codexCommand = CodexHooksMerge.hookCommand(interpreter: "/usr/bin/python3", adapterPath: paths.codexHook)
        let codexJSON = try CodexHooksMerge.merge(
            existingData: nil, interpreter: "/usr/bin/python3", adapterPath: paths.codexHook).data
        #expect(DoctorHookEntrypoints.firstCommand(in: codexJSON) {
            CodexHooksMerge.matchesCurrentHook($0, adapterPath: paths.codexHook)
        } == codexCommand)

        let cursorCommand = CursorHooksMerge.hookCommand(interpreter: "/usr/bin/python3", adapterPath: paths.cursorHook)
        let cursorJSON = try CursorHooksMerge.merge(
            existingData: nil, interpreter: "/usr/bin/python3", adapterPath: paths.cursorHook).data
        #expect(DoctorHookEntrypoints.firstCommand(in: cursorJSON, under: CursorHooksMerge.beforeShellKey) {
            CursorHooksMerge.matchesCurrentHook($0, adapterPath: paths.cursorHook)
        } == cursorCommand)
    }

    /// 18 Dec: a newer doctor read an earlier rv's Pi, OpenCode, OpenClaw
    /// and Hermes plugins as wired but couldn't find their rv, so it said
    /// they "couldn't run". The proof goes through the rv the plugin names.
    @Test(arguments: [HookHost.pi, .opencode, .openclaw, .hermes])
    func anEarlierRvsPluginIsProvedThroughItsRv(_ host: HookHost) throws {
        let paths = OwnedPaths(home: testHomeDirectory("/home/u"))
        let earlier = try host.adapterResource().rendered(rvPath: "/home/u/.local/bin/rv")
            + "\n# a line an older rv had and this one doesn't\n"
        #expect(DoctorHookEntrypoints.entrypoint(host: host, adapter: Data(earlier.utf8), paths: paths, fileManager: .default)
            == HookEntrypoint(host: host, invocation: .argv(["/home/u/.local/bin/rv", "hook", "--host", host.rawValue])))
    }
}
