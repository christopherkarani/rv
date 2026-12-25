import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVHooks
import RVIPC
import RVPolicy
import RVService
import RVXPC
@testable import RVCLI
import RVPresentation

struct LocalControlBoundaryTests {
    @Test func missingServiceDeniesEveryHostWithoutEvaluatingInput() async throws {
        let client = try isolatedClient(transport: nil)
        for host in HookHost.allCases {
            let wire = await client.hookEvaluate(host: host, stdin: "{}", whenDown: .deny)
            #expect(wire == HookDaemonFallback.wire(host: host, failure: .connection, mode: .deny, owner: .unknown))
            #expect(!wire.stdout.isEmpty)
            if host == .codex {
                #expect(wire.exitCode == 2)
                #expect(!wire.stderr.isEmpty)
            }
        }
    }

    @Test func protocolFailureDeniesWithoutLocalHookAuthority() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            responseResult: .error(.protocolSkew(.protocolSkew))
        )
        let client = try isolatedClient(transport: transport)
        let wire = await client.hookEvaluate(host: .grok, stdin: "{}", whenDown: .deny)
        #expect(wire == HookDaemonFallback.wire(host: .grok, failure: .protocol, mode: .deny, owner: .unknown))
        #expect(transport.invalidationCount == 1)
    }

#if canImport(XPC)
    @Test func daemonAuthenticationFailureDeniesAsUntrustedEvenWhenAsking() async throws {
        let client = try isolatedClient(transport: DaemonAuthFailingTransport())
        let wire = await client.hookEvaluate(host: .claude, stdin: "{}", whenDown: .ask)
        #expect(wire == HookDaemonFallback.wire(host: .claude, failure: .untrusted, mode: .deny, owner: .unknown))
        #expect(wire.stdout.contains("failed its identity check"))
    }
#endif

    @Test func diagnosticFallbackCannotHonorOrConsumeExistingGrant() async throws {
        let directory = try isolatedAllowOnceDirectory()
        let client = try isolatedClient(transport: nil, allowOnceDirectory: directory)
        let store = AllowOnceStore(baseDirectory: directory)
        // A granted projection row exists on disk (no memory grant: no
        // daemon, no ceremony). The diagnostic fallback must deny anyway.
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        let code = try await store.mint(
            matchingView: "git reset --hard",
            cwd: wd("/tmp/ws"),
            ruleID: nil,
            tty: tty,
            now: Date()
        )
        _ = try await store.redeem(code: code.rawValue, tty: tty, now: Date())
        let result = await client.evaluateResult(command: ShellCommand(rawValue: "git reset --hard"), cwd: wd("/tmp/ws"))
        guard case .deny = result.decision else {
            Issue.record("diagnostic fallback must not honor a grant")
            return
        }
        let rows = await store.list(now: Date())
        #expect(!rows.isEmpty)
    }

    @Test func agentCannotPlantHostAskGrant() async throws {
        // Step 8B: no client API plants grants. A legacy spend envelope
        // evaluates as an ordinary shell request through the hook door.
        let directory = try isolatedAllowOnceDirectory()
        let client = try isolatedClient(transport: nil, allowOnceDirectory: directory)
        let stdin = """
        {"toolName":"bash","cwd":"/tmp/ws","input":{"command":"git reset --hard"},"hostAsk":"spend"}
        """
        let wire = await hookWire(host: .pi, stdin: stdin, world: hookWorld { command, cwd in
            await client.evaluateResult(command: command, cwd: cwd)
        })
        #expect(wire.stdout.isEmpty == false)
        let rows = await AllowOnceStore(baseDirectory: directory).list(now: Date())
        #expect(rows.isEmpty)
    }

    @Test func ttyCannotAuthorizeDirectGrantWrites() async throws {
        // A TTY alone is not authority: without device-owner
        // authentication the tripwire refuses and nothing is written. The
        // CLI can only redeem codes, never plant grants (plants are
        // daemon-internal, via attestation or the resolve ceremony).
        let directory = try isolatedAllowOnceDirectory()
        let store = AllowOnceStore(baseDirectory: directory)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        await #expect(throws: AllowOnceAuthError.required) {
            try await withCLIProcess {
                _ = try await AllowOnceCLI.mint(command: ShellCommand(rawValue: "echo harmless"), cwd: wd("/tmp/ws"), tty: tty, robot: false, store: store, now: Date())
            }
        }
        // Unknown codes report unknownCode without prompting LA: no
        // Touch ID for garbage (finding 8). The tripwire still guards
        // minted codes (see redeemWithoutDaemonFailsClosedAndKeepsPending).
        await #expect(throws: AllowOnceError.unknownCode) {
            try await withCLIProcess {
                _ = try await AllowOnceCLI.redeem(code: "abcdef", tty: tty, robot: false, store: store, now: Date())
            }
        }
        let rows = await store.list(now: Date())
        #expect(rows.isEmpty)
        // Without owner authentication the abandon gate refuses before any
        // workspace is touched.
        await #expect(throws: ExitCode(EX_NOPERM)) {
            try await withCLIProcess { try await WorkspaceCommandRun.abandon("/tmp/ws") }
        }
    }
    @Test func abandonBodyBehindGateRefusesUnknownProject() throws {
        // The gate throws first (pinned above); the restored body behind
        // it refuses a project with no blocked workspace instead of
        // silently succeeding. A random path can never be blocked, so this
        // only exercises the refused/failed error path — never a mutation.
        #expect(throws: ValidationError.self) {
            try WorkspaceCommandRun.abandonBlockedWorkspace(
                "/tmp/ws-definitely-not-a-workspace-\(UUID().uuidString)")
        }
    }

    @Test func permanentAllowlistMutationsRequireOwnerAuthorization() async throws {
        let add = try AllowlistAdd.parse(["core.git:reset-hard", "--reason", "operator exception"])
        let exact = try AllowlistAddCommand.parse(["echo harmless", "--reason", "operator exception"])
        let remove = try AllowlistRemove.parse(["core.git:reset-hard"])
        // No owner authentication given: every loosening refuses.
        try await withCLIProcess(home: try isolatedHome()) {
            await #expect(throws: ExitCode(EX_NOPERM)) { try await add.run() }
            await #expect(throws: ExitCode(EX_NOPERM)) { try await exact.run() }
            // Off a terminal the allowlist store still needs a person at
            // their own terminal: 77, "needs you" (the one look's exit table).
            await #expect(throws: ExitCode(EX_NOPERM)) { try await remove.run() }
        }
        // Removing an exception only tightens, so at a terminal it never
        // asks for the owner: no owner refusal, whatever else it says.
        try await withCLIProcess(home: try isolatedHome(), stdinIsTTY: true, stdoutIsTTY: true) {
            do {
                try await remove.run()
            } catch let code as ExitCode {
                #expect(code != ExitCode(EX_NOPERM))
            } catch {}
        }
    }

    @Test func safetyMutationRequiresOwnerAuthorization() async throws {
        let home = try isolatedHome()
        try await withCLIProcess(home: home) {
            await #expect(throws: ExitCode(EX_NOPERM)) { try await Safety.parse(["normal"]).run() }
            await #expect(throws: ExitCode(EX_NOPERM)) { try await Safety.parse(["strict"]).run() }
        }
        #expect(SafetyStore(configDirectory: RVPolicyPaths.configDirectory(home: home)).loadMachine() == .normal)
    }

    @Test func setupRunsUnauthenticated_uninstallRequiresDeviceOwnerAuth() async throws {
        // Step 8B P9: `rv setup` only writes rv-owned hooks, the
        // LaunchAgent, and config — it adds oversight and cannot
        // manufacture ALLOW — so one-click install runs without
        // device-owner authentication. `rv uninstall` sheds oversight, so
        // the command requires one LA tripwire before the ceremony; without
        // it nothing is removed.
        let home = try isolatedHome()
        let layout = OwnedPaths(home: home)
        let environment = ["HOME": home.rawValue, "PATH": "/usr/bin:/bin"]
        try FileManager.default.createDirectory(
            atPath: layout.museDirectory, withIntermediateDirectories: true)
        try Data(#"{"schema_version":1}"#.utf8).write(to: URL(fileURLWithPath: layout.museSettings))
        try await withCLIProcess(environment: environment) {
            await #expect(throws: ExitCode(0)) {
                try await Setup.parse(["--robot"]).run()
            }
            #expect(FileManager.default.fileExists(atPath: layout.configDirectory))
            #expect(FileManager.default.fileExists(atPath: layout.museHooks))
        }
        try await withCLIProcess(environment: environment) {
            await #expect(throws: ExitCode(EX_NOPERM)) {
                try await Uninstall.parse(["--robot"]).run()
            }
            #expect(FileManager.default.fileExists(atPath: layout.configDirectory))
            #expect(FileManager.default.fileExists(atPath: layout.museHooks))
        }
        try await withCLIProcess(environment: environment, ownerAuthOutcome: .authenticated) {
            await #expect(throws: ExitCode(0)) {
                try await Uninstall.parse(["--robot"]).run()
            }
            #expect(FileManager.default.fileExists(atPath: layout.museHooks) == false)
            let settings = try String(contentsOfFile: layout.museSettings, encoding: .utf8)
            #expect(settings.contains("managed_hooks_path") == false)
        }
        try withTempHome { root, tempLayout, launchctl in
            let setupEnvironment = env(home: root, launchctl: launchctl)
            let installed = SetupRun.setup(setupEnvironment, force: true)
            #expect(installed.exitCode == 0)
            #expect(FileManager.default.fileExists(atPath: tempLayout.launchAgent))
            let removed = SetupRun.uninstall(setupEnvironment)
            #expect(removed.exitCode == 0)
            #expect(!FileManager.default.fileExists(atPath: tempLayout.launchAgent))
        }
    }

    @Test func hookServiceLivenessTrueWhenSnapshotAnswers() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            responseResult: .doctorSnapshot(DoctorSnapshotReply(
                serviceSemver: "1.0.0",
                state: .running,
                idleExitSeconds: 300,
                packsEnabled: [],
                checks: []
            ))
        )
        let client = try isolatedClient(transport: transport)
        #expect(await client.verifyHookService(attempts: 1, retryDelayNanoseconds: 0) == true)
        #expect(transport.sendCount == 1)
    }

    @Test func hookServiceLivenessFalseWithoutTransport() async throws {
        let client = try isolatedClient(transport: nil)
        #expect(await client.verifyHookService(attempts: 1, retryDelayNanoseconds: 0) == false)
    }

    @Test func hookServiceLivenessRetriesThenGivesUp() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            sendError: .timeout
        )
        let client = try isolatedClient(transport: transport)
        #expect(await client.verifyHookService(attempts: 3, retryDelayNanoseconds: 0) == false)
        #expect(transport.sendCount == 3)
    }

    @Test func hookServiceProbeClassifiesAMissLikeAHook() async throws {
        let ack = HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok)
        let answering = ScriptedTransport(ack: ack, responseResult: .doctorSnapshot(DoctorSnapshotReply(
            serviceSemver: "1.0.0", state: .running, idleExitSeconds: 300, packsEnabled: [], checks: []
        )))
        #expect(try await isolatedClient(transport: answering).probeHookService() == nil)
        // Only a positive absence is `.unreachable`; busy or dropped is not.
        let absent = ScriptedTransport(ack: ack, sendError: .connectFailed)
        #expect(try await isolatedClient(transport: absent).probeHookService() == .unreachable)
        let slow = ScriptedTransport(ack: ack, sendError: .timeout)
        #expect(try await isolatedClient(transport: slow).probeHookService() == .timeout)
        let dropped = ScriptedTransport(ack: ack, sendError: .interrupted)
        #expect(try await isolatedClient(transport: dropped).probeHookService() == .connection)
        #expect(try await isolatedClient(transport: nil).probeHookService() == .connection)
    }

    @Test func setupOutcomeRunsTheFlowWithTheCallersContext() async throws {
        // The flow runs on its own thread (its readiness wait blocks); the
        // test seam must cross with it so setup never sees the live HOME.
        // An isolated HOME does not own the real service, so no probe runs.
        let (outcome, home) = try await wiredSetupOutcome()
        #expect(outcome.exitCode == 0)
        let settings = try String(
            contentsOfFile: home.rawValue + "/.config/muse/settings.json", encoding: .utf8)
        #expect(settings != #"{"schema_version":1}"#, "setup wired the isolated HOME's muse")
    }

    @Test func observeSetupInstallsInTheOnePosture_soADownServiceBlocks() async throws {
        // Watch mode is gone (0.4.0): `--observe` installs in the one
        // posture, so a dead rvd blocks and the warning says so.
        let (outcome, _) = try await wiredSetupOutcome(serviceUp: false, observe: true)
        #expect(outcome.exitCode == 0)
        #expect(outcome.stderr.contains("Watch mode is gone."))
        #expect(outcome.stderr.contains(SetupServiceWarning.text))
        #expect(!outcome.stderr.contains(SetupServiceWarning.observeText))
        #expect(SetupServiceWarning.observeText.contains("rv doctor"))
    }

    @Test func setupStaysQuietWhenWiredHostsHaveALiveService() async throws {
        let (outcome, _) = try await wiredSetupOutcome(serviceUp: true)
        #expect(outcome.exitCode == 0)
        #expect(!outcome.stderr.contains("rv doctor"))
    }

    #if !canImport(XPC)
    /// rvd's Unix socket answers only a hello on a fresh connection, so the
    /// hook-door probe must say hello before its snapshot (as `route()`
    /// does); without it a running rvd read as silent and `rv setup`'s
    /// readiness wait failed on every systemd login.
    @Test func linuxHookProbesSayHelloFirst() async throws {
        let ack = HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok)
        let snapshot = IPCResult.doctorSnapshot(DoctorSnapshotReply(
            serviceSemver: "1.0.0", state: .running, idleExitSeconds: 300, packsEnabled: [], checks: []
        ))
        let verified = ScriptedTransport(ack: ack, responseResult: snapshot)
        #expect(try await isolatedClient(transport: verified).verifyHookService(attempts: 1, retryDelayNanoseconds: 0))
        #expect(verified.helloCount == 1)
        let probed = ScriptedTransport(ack: ack, responseResult: snapshot)
        #expect(try await isolatedClient(transport: probed).probeHookService() == nil)
        #expect(probed.helloCount == 1)
        // A daemon that is gone fails the hello itself: positive absence.
        let absent = ScriptedTransport(ack: ack, helloError: .connectFailed)
        #expect(try await isolatedClient(transport: absent).probeHookService() == .unreachable)
        #expect(absent.sendCount == 0)
        // A skewed rvd answered, but hooks would not trust it.
        let skewed = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .skew(.majorVersion)),
            responseResult: snapshot
        )
        #expect(try await isolatedClient(transport: skewed).probeHookService() == .protocol)
        #expect(try await isolatedClient(transport: skewed).verifyHookService(attempts: 1, retryDelayNanoseconds: 0) == false)
    }
    #endif

    /// Runs setup against a home with one wired host and a stubbed probe.
    /// Asserted on the outcome, not a captured fd: fd capture deadlocks
    /// under parallel test execution.
    private func wiredSetupOutcome(
        serviceUp: Bool = true,
        observe: Bool = false
    ) async throws -> (SetupOutcome, HomeDirectory) {
        let home = try isolatedHome()
        let museDir = URL(fileURLWithPath: home.rawValue).appendingPathComponent(".config/muse")
        try FileManager.default.createDirectory(at: museDir, withIntermediateDirectories: true)
        try #"{"schema_version":1}"#.write(
            to: museDir.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8
        )
        // A slot only reads `.wired` when the baked rv path and its rv-cli
        // sibling are executable. Stubbed, never executed.
        let binDir = URL(fileURLWithPath: home.rawValue).appendingPathComponent(".local/bin")
        try writeExecutableScript(at: binDir.appendingPathComponent("rv"), source: "#!/bin/sh\nexit 0\n")
        try writeExecutableScript(at: binDir.appendingPathComponent("rv-cli"), source: "#!/bin/sh\nexit 0\n")
        let environment = ["HOME": home.rawValue, "PATH": "/usr/bin:/bin"]
        let outcome = try await withCLIProcess(environment: environment) {
            await Setup().setupOutcome(
                intent: SetupIntent(
                    kind: .install,
                    force: false,
                    appearance: .robot,
                    animate: false,
                    ceremonyKind: .setup,
                    observe: observe
                ),
                clock: LiveSetupCeremonyClock(),
                write: { _ in },
                probeService: { _ in serviceUp },
                authenticate: {}
            )
        }
        return (outcome, home)
    }

}

#if canImport(XPC)
/// Hook consult connects, then the daemon fails verification.
private struct DaemonAuthFailingTransport: ServiceTransport {
    func hello(clientSemver: String) async throws -> HelloAckView {
        HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok)
    }

    func send(_ body: Data) async throws -> Data {
        Data()
    }

    func sendHookConsult(_ body: Data, timeoutMs: Int) async throws -> Data {
        throw XPCEvaluateClientError.authenticationFailed
    }

    func invalidate() {}
}
#endif
