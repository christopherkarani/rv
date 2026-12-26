#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Synchronization
import Testing
@testable import RVIsolation
@testable import RVIsolationCore
@testable import RVSecrets

private let runSecrets = """
    {"version":1,"secrets":[
      {"name":"OPENAI_API_KEY","source":{"hostEnvironment":{"variable":"FAKE_OPENAI"}},
       "delivery":{"gateway":{"upstream":"https://api.example.com/v1","baseURLEnv":"OPENAI_BASE_URL",
                              "placeholderPrefix":"sk-"}}},
      {"name":"CODEX_ONLY","agents":["codex"],"source":{"hostEnvironment":{"variable":"FAKE_OPENAI"}},
       "delivery":{"gateway":{"upstream":"https://api.example.com/v1","baseURLEnv":"CODEX_BASE_URL"}}},
      {"name":"GH_TOKEN","source":{"hostEnvironment":{"variable":"FAKE_GH"}},"delivery":{"environment":{}}}
    ]}
    """

private let realOpenAI = "sk-live-REAL-0123456789"

private func configuration(_ json: String = runSecrets) throws -> SecretsConfiguration {
    try SecretsConfiguration.decode(Data(json.utf8)).get()
}

private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-run-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private final class Notices: Sendable {
    let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    var sink: @Sendable (String) -> Void { { line in self.lines.withLock { $0.append(line) } } }
}

extension GatewayPeerCheck {
    /// Answers `member` for every peer: a check that binds nothing.
    static let alwaysMember = GatewayPeerCheck(verify: { _, _ in .member })
    static let neverAnswers = GatewayPeerCheck(verify: { _, _ in .unverifiable })
}

/// Lets a stub peer check through, so the logic after the capability probe runs.
private let capable: @Sendable (GatewayPeerCheck) -> SecretRunRefusal? = { _ in nil }

/// Whether the real spawn and kernel peer check work here.
private let hostRunsSecretRun = SecretRunCapability.check(.runtime) == nil

/// One value behind a lock, to share with a closure or a thread.
private final class Shared<Value: Sendable>: Sendable {
    private let state: Mutex<Value>
    init(_ value: Value) { state = Mutex(value) }
    var value: Value { state.withLock { $0 } }
    func set(_ value: Value) { state.withLock { $0 = value } }
}

/// Signal guards that install nothing: the test process keeps its own
/// dispositions, so children other suites spawn meanwhile inherit none of
/// rv's ignored signals. Tests drive forwarding with `deliver`; real guards
/// and real signals run in `rv-run-probe` (`SecretRunProbeTests`).
private let detachedSignals: @Sendable () -> SecretRunSignals = { SecretRunSignals(detached: []) }

private func context(
    _ fixture: SecretsFixture, directory: URL, peers: GatewayPeerCheck,
    capability: @escaping @Sendable (GatewayPeerCheck) -> SecretRunRefusal? = capable,
    transport: SecretUpstreamTransport = RecordingUpstream().transport, notices: Notices = Notices(),
    environment: [String: String] = ["PATH": "/usr/bin:/bin"],
    signals: @escaping @Sendable () -> SecretRunSignals = detachedSignals, bound: Shared<pid_t>? = nil
) -> SecretRunContext {
    SecretRunContext(
        configDirectory: fixture.directory, resolver: fakeResolver, transport: transport, peers: peers,
        capability: capability, environment: environment, directory: directory.path,
        manageTerminal: false, notice: notices.sink, signals: signals,
        bound: { group in bound?.set(group.pgid.rawValue) })
}

/// Runs `body` on a thread of its own, so a regression that blocks in
/// `waitid` fails the test instead of hanging it (`.timeLimit` cannot
/// preempt a blocked thread). After `seconds` the group `group` holds, once
/// known, is killed, which ends any wait in `supervise`.
private func bounded(
    _ seconds: Double = 30, killing group: Shared<pid_t>? = nil,
    _ body: @escaping @Sendable () -> Result<Int32, SecretRunRefusal>
) -> Result<Int32, SecretRunRefusal>? {
    let outcome = Shared<Result<Int32, SecretRunRefusal>?>(nil)
    let finished = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        outcome.set(body())
        finished.signal()
    }
    guard finished.wait(timeout: .now() + seconds) == .timedOut else { return outcome.value }
    Issue.record("the launch did not return within \(Int(seconds)) seconds")
    if let pgid = group?.value, pgid > 1 { _ = kill(-pgid, SIGKILL) }
    _ = finished.wait(timeout: .now() + 10)
    return outcome.value
}

@Suite("SecretRun selection and environment")
struct SecretRunPlanTests {
    @Test func explicitSecretsAreKeptInOrderWithoutDuplicates() throws {
        let selection = try SecretRunSelection.resolve(
            configuration(), requested: ["OPENAI_API_KEY", "OPENAI_API_KEY"], all: false).get()
        #expect(selection.names == ["OPENAI_API_KEY"])
        #expect(selection.skipped.isEmpty)
    }

    @Test func explicitSecretsThatCannotBePlaceholdersAreRefused() throws {
        let config = try configuration()
        #expect(SecretRunSelection.resolve(config, requested: ["NOPE"], all: false) == .failure(.unknownSecret("NOPE")))
        #expect(SecretRunSelection.resolve(config, requested: ["OPENAI_API_KEY", "GH_TOKEN"], all: false)
            == .failure(.realValueDelivery("GH_TOKEN")))
        #expect(SecretRunSelection.resolve(config, requested: ["CODEX_ONLY"], all: false)
            == .failure(.agentScoped(secret: "CODEX_ONLY", agents: ["codex"])))
    }

    @Test func nothingSelectedIsRefused() throws {
        #expect(SecretRunSelection.resolve(try configuration(), requested: [], all: false) == .failure(.noSecretsSelected))
        #expect(SecretRunSelection.resolve(.empty, requested: [], all: true) == .failure(.noSecretsSelected))
    }

    @Test func allTakesEveryPlaceholderSecretAndNamesTheRest() throws {
        let config = try configuration()
        let selection = try SecretRunSelection.resolve(config, requested: [], all: true).get()
        #expect(selection.names == ["OPENAI_API_KEY"])
        #expect(selection.skipped == [
            SecretRunSkip(
                name: "CODEX_ONLY", reason: .agentScoped(["codex"]),
                definition: try #require(config.secret(named: "CODEX_ONLY"))),
            SecretRunSkip(
                name: "GH_TOKEN", reason: .realValueDelivery, definition: try #require(config.secret(named: "GH_TOKEN"))),
        ])
    }

    @Test func allWithOnlyUnstageableSecretsIsRefused() throws {
        let config = try configuration("""
            {"version":1,"secrets":[
              {"name":"GH_TOKEN","source":{"hostEnvironment":{"variable":"FAKE_GH"}},"delivery":{"environment":{}}}
            ]}
            """)
        let skip = SecretRunSkip(
            name: "GH_TOKEN", reason: .realValueDelivery, definition: try #require(config.secret(named: "GH_TOKEN")))
        #expect(SecretRunSelection.resolve(config, requested: [], all: true)
            == .failure(.nothingStageable(skipped: [skip])))
    }

    @Test func environmentDropsTheParentsRealValuesAndCarriesOnlyTheLease() throws {
        let openAI = try #require(try configuration().secret(named: "OPENAI_API_KEY"))
        let aws = SecretDefinition(
            name: "AWS_MAIN", source: .hostEnvironment(variable: "FAKE_AWS"),
            delivery: .awsSigV4(AWSSigningBinding(
                upstream: URL(string: "https://s3.us-east-1.amazonaws.com")!, region: "us-east-1", service: "s3",
                endpointEnv: "AWS_ENDPOINT_URL_S3")))
        let parent = [
            "PATH": "/usr/bin:/bin", "KEEP": "1",
            "OPENAI_API_KEY": realOpenAI, "OPENAI_BASE_URL": "https://real.example.com",
            "AWS_ACCESS_KEY_ID": "AKIAREALREALREAL", "AWS_SECRET_ACCESS_KEY": "real-secret-key",
            "AWS_SESSION_TOKEN": "real-session-token", "AWS_SECURITY_TOKEN": "real-security-token",
            "AWS_REGION": "eu-west-1",
        ]
        let lease: [(name: String, value: String)] = [
            ("OPENAI_API_KEY", "sk-rvph_0123"), ("OPENAI_BASE_URL", "http://127.0.0.1:9/s/OPENAI_API_KEY"),
            ("AWS_ACCESS_KEY_ID", "rvph_4567"), ("AWS_SECRET_ACCESS_KEY", "rv-unused-00"),
            ("AWS_REGION", "us-east-1"), ("AWS_ENDPOINT_URL_S3", "http://127.0.0.1:9/s/AWS_MAIN"),
        ]
        let built = SecretRunEnvironment.build(
            parent: parent, selected: [openAI, aws], skipped: [], lease: lease, realValues: [])
        #expect(built == [
            "PATH": "/usr/bin:/bin", "KEEP": "1",
            "OPENAI_API_KEY": "sk-rvph_0123", "OPENAI_BASE_URL": "http://127.0.0.1:9/s/OPENAI_API_KEY",
            "AWS_ACCESS_KEY_ID": "rvph_4567", "AWS_SECRET_ACCESS_KEY": "rv-unused-00",
            "AWS_REGION": "us-east-1", "AWS_ENDPOINT_URL_S3": "http://127.0.0.1:9/s/AWS_MAIN",
        ])
        let entries = SecretRunEnvironment.entries(built).joined(separator: "\n")
        #expect(entries.contains("REAL") == false)
        #expect(entries.contains("real") == false)
    }

    /// A secret read from the host environment has its real value in a
    /// variable of its own: the child must not inherit that one either.
    @Test func environmentDropsTheVariableAHostEnvironmentSourceReads() throws {
        let openAI = try #require(try configuration().secret(named: "OPENAI_API_KEY"))
        let parent = ["PATH": "/usr/bin:/bin", "FAKE_OPENAI": realOpenAI, "FAKE_GH": "gh-unselected"]
        let built = SecretRunEnvironment.build(
            parent: parent, selected: [openAI], skipped: [], lease: [("OPENAI_API_KEY", "sk-rvph_0123")], realValues: [])
        #expect(built == ["PATH": "/usr/bin:/bin", "FAKE_GH": "gh-unselected", "OPENAI_API_KEY": "sk-rvph_0123"])
    }

    /// A client that honours `HTTP_PROXY` would otherwise ask the proxy for
    /// `http://127.0.0.1:…/s/NAME`, and hand it the placeholder.
    @Test func theGatewayIsReachedPastAnOuterProxy() {
        func build(_ parent: [String: String]) -> [String: String] {
            SecretRunEnvironment.build(parent: parent, selected: [], skipped: [], lease: [], realValues: [])
        }
        let proxy = "http://proxy.example:3128"
        for name in ["HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"] {
            #expect(build([name: proxy]) == [name: proxy, "NO_PROXY": "127.0.0.1", "no_proxy": "127.0.0.1"])
        }
        // What was excepted stays excepted, for clients that read either name.
        #expect(build(["HTTP_PROXY": proxy, "NO_PROXY": "localhost, .corp"])
            == ["HTTP_PROXY": proxy, "NO_PROXY": "localhost,.corp,127.0.0.1", "no_proxy": "localhost,.corp,127.0.0.1"])
        #expect(build(["http_proxy": proxy, "NO_PROXY": "a", "no_proxy": "127.0.0.1,b"])
            == ["http_proxy": proxy, "NO_PROXY": "a,127.0.0.1", "no_proxy": "127.0.0.1,b"])
        #expect(build(["HTTP_PROXY": proxy, "no_proxy": "*"]) == ["HTTP_PROXY": proxy, "NO_PROXY": "*", "no_proxy": "*"])
        // rv's gateway is plain HTTP, so an HTTPS proxy alone changes nothing.
        for untouched in [["HTTPS_PROXY": proxy], ["HTTP_PROXY": ""], ["NO_PROXY": "a"]] { #expect(build(untouched) == untouched) }
    }

    /// A store login lets the command fetch the real value itself: the token
    /// rv's Vault provider reads goes when a selected secret comes from
    /// Vault, and stays when none does. The server address is no secret.
    @Test func environmentDropsTheLoginOfAProviderBackingASelectedSecret() throws {
        let vault = SecretDefinition(
            name: "VAULTED", source: .vault(path: "secret/data/app", field: "key", address: nil),
            delivery: .gateway(SecretGatewayBinding(
                upstream: URL(string: "https://api.example.com")!, baseURLEnv: "VAULTED_BASE_URL")))
        let openAI = try #require(try configuration().secret(named: "OPENAI_API_KEY"))
        let parent = ["PATH": "/usr/bin:/bin", "VAULT_TOKEN": "hvs.real", "VAULT_ADDR": "https://vault.example.com"]
        let fromVault = SecretRunEnvironment.build(parent: parent, selected: [vault], skipped: [], lease: [], realValues: [])
        #expect(fromVault == ["PATH": "/usr/bin:/bin", "VAULT_ADDR": "https://vault.example.com"])
        let elsewhere = SecretRunEnvironment.build(parent: parent, selected: [openAI], skipped: [], lease: [], realValues: [])
        #expect(elsewhere == parent)
    }

    /// The real value may sit under any name (a `.env` loader, a copy the
    /// shell made): every variable holding a selected secret's value is
    /// dropped, padded with whitespace, or inside a longer value (an
    /// `Authorization` line), and nothing else is.
    @Test func environmentDropsAnyVariableHoldingASelectedSecretsValue() throws {
        let openAI = try #require(try configuration().secret(named: "OPENAI_API_KEY"))
        let parent = [
            "PATH": "/usr/bin:/bin", "DOTENV_OPENAI": realOpenAI, "PADDED": " \(realOpenAI)\n",
            "AWS_KEY_COPY": "AKIAREALREALREAL", "PREFIXED": "x\(realOpenAI)", "OTHER": "sk-live-other",
        ]
        let real = [try #require(SecretValue(realOpenAI)), try #require(SecretValue("AKIAREALREALREAL"))]
        let built = SecretRunEnvironment.build(
            parent: parent, selected: [openAI], skipped: [], lease: [("OPENAI_API_KEY", "sk-rvph_0123")],
            realValues: real)
        #expect(built == ["PATH": "/usr/bin:/bin", "OTHER": "sk-live-other", "OPENAI_API_KEY": "sk-rvph_0123"])
        #expect(SecretRunEnvironment.copies(parent: parent, realValues: real)
            == ["AWS_KEY_COPY", "DOTENV_OPENAI", "PADDED", "PREFIXED"])
    }

    /// A value of 12 bytes or more also drops a variable it appears inside;
    /// a shorter one (a PIN, a short id) only an exact copy, so it does not
    /// take unrelated variables with it.
    @Test func onlyValuesOfTwelveBytesOrMoreDropVariablesContainingThem() throws {
        let twelve = try #require(SecretValue("abcdef123456"))
        let eleven = try #require(SecretValue("abcdef12345"))
        let parent = [
            "PATH": "/usr/bin:/bin", "HEADER": "Bearer abcdef123456", "SHORT_INSIDE": "x-abcdef12345-y",
            "SHORT_EXACT": "abcdef12345",
        ]
        #expect(SecretRunEnvironment.copies(parent: parent, realValues: [twelve]) == ["HEADER"])
        #expect(SecretRunEnvironment.copies(parent: parent, realValues: [eleven]) == ["SHORT_EXACT"])
    }

    /// `--all` passes over environment-delivered and agent-scoped secrets;
    /// whatever they would have set, and the variable a host-environment
    /// source reads, is not inherited either.
    @Test func environmentDropsWhatSkippedSecretsWouldHaveSetOrBeenReadFrom() throws {
        let config = try configuration()
        let openAI = try #require(config.secret(named: "OPENAI_API_KEY"))
        let skipped = [try #require(config.secret(named: "GH_TOKEN")), try #require(config.secret(named: "CODEX_ONLY"))]
        let parent = [
            "PATH": "/usr/bin:/bin", "KEEP": "1", "GH_TOKEN": "ghp_realtoken", "FAKE_GH": "ghp_realtoken",
            "CODEX_ONLY": "sk-codex-real", "CODEX_BASE_URL": "https://real.example.com",
        ]
        let built = SecretRunEnvironment.build(
            parent: parent, selected: [openAI], skipped: skipped, lease: [("OPENAI_API_KEY", "sk-rvph_0123")],
            realValues: [])
        #expect(built == ["PATH": "/usr/bin:/bin", "KEEP": "1", "OPENAI_API_KEY": "sk-rvph_0123"])
    }

    /// rv gives the terminal away only from the foreground and takes it
    /// back only if it gave it: a backgrounded rv leaves it with the shell.
    @Test func terminalIsHandedFromTheForegroundAndReclaimedOnlyIfHanded() {
        var job = SecretRunJobControl()
        #expect(job.handsTerminal(rvInForeground: true, sharesGroup: false, rvIgnoresInterrupt: false, to: 100) == true)
        #expect(job.reclaimsTerminal(foreground: 100, foregroundAlive: true) == true)  // Ctrl-Z
        #expect(job.reclaimsTerminal(foreground: 100, foregroundAlive: true) == false)  // nothing left to take back
        #expect(job.handsTerminal(rvInForeground: false, sharesGroup: false, rvIgnoresInterrupt: false, to: 100) == false)  // `bg`
        #expect(job.reclaimsTerminal(foreground: 7, foregroundAlive: true) == false)  // stops in the background
        #expect(job.handsTerminal(rvInForeground: true, sharesGroup: false, rvIgnoresInterrupt: false, to: 100) == true)  // `fg`
        #expect(job.reclaimsTerminal(foreground: 100, foregroundAlive: false) == true)  // the command's group is gone

        var background = SecretRunJobControl()
        #expect(background.handsTerminal(rvInForeground: false, sharesGroup: false, rvIgnoresInterrupt: false, to: 100) == false)  // `rv run … &`
        #expect(background.reclaimsTerminal(foreground: 100, foregroundAlive: true) == false)
    }

    /// While rv was stopped the shell gave the terminal to another job: rv
    /// leaves it there. It takes it only from its command's group, from a
    /// group nobody is in any more, and never when the foreground is unknown.
    @Test func terminalAnotherJobHoldsIsNotTakenBack() {
        var job = SecretRunJobControl()
        #expect(job.handsTerminal(rvInForeground: true, sharesGroup: false, rvIgnoresInterrupt: false, to: 100) == true)
        #expect(job.reclaimsTerminal(foreground: 200, foregroundAlive: true) == false)
        #expect(job.handedTo == nil)

        #expect(job.handsTerminal(rvInForeground: true, sharesGroup: false, rvIgnoresInterrupt: false, to: 100) == true)
        #expect(job.reclaimsTerminal(foreground: 200, foregroundAlive: false) == true)

        #expect(job.handsTerminal(rvInForeground: true, sharesGroup: false, rvIgnoresInterrupt: false, to: 100) == true)
        #expect(job.reclaimsTerminal(foreground: nil, foregroundAlive: false) == false)
    }

    /// In a pipeline (`rv run -- x | less`) rv's group holds the other
    /// commands, which must keep the terminal: rv hands nothing. rv's own
    /// parent chain (a shell without job control) does not count.
    @Test func terminalIsNotHandedWhenRvSharesItsGroup() {
        let rv: pid_t = 500
        #expect(SecretRunJobControl.sharesGroup(members: [rv, 400], rv: rv, ancestors: [400, 1]) == false)
        #expect(SecretRunJobControl.sharesGroup(members: [rv, 400, 501], rv: rv, ancestors: [400]))
        #expect(SecretRunJobControl.sharesGroup(members: [], rv: rv, ancestors: []))  // unreadable: shared
        var job = SecretRunJobControl()
        #expect(job.handsTerminal(rvInForeground: true, sharesGroup: true, rvIgnoresInterrupt: false, to: 100) == false)
        #expect(job.reclaimsTerminal(foreground: 100, foregroundAlive: true) == false)
    }

    /// rv started in the background by a shell without job control (`rv
    /// run … &` in a script) inherits SIGINT ignored, and the terminal
    /// belongs to the script's foreground: rv hands nothing.
    @Test func terminalIsNotHandedWhenRvInheritedInterruptIgnored() {
        var job = SecretRunJobControl()
        #expect(job.handsTerminal(rvInForeground: true, sharesGroup: false, rvIgnoresInterrupt: true, to: 100) == false)
        #expect(job.handedTo == nil)
        #expect(job.reclaimsTerminal(foreground: 100, foregroundAlive: true) == false)
    }

    /// When rv holds the hand-off back because it shares its group, it says
    /// so once per run, and only when it holds the foreground at all.
    @Test func aHandOffHeldBackForSharingIsToldOnce() {
        var job = SecretRunJobControl()
        #expect(job.tellsHeldBack(rvInForeground: false, sharesGroup: true) == false)
        #expect(job.tellsHeldBack(rvInForeground: true, sharesGroup: false) == false)
        #expect(job.tellsHeldBack(rvInForeground: true, sharesGroup: true) == true)
        #expect(job.tellsHeldBack(rvInForeground: true, sharesGroup: true) == false)
    }

    /// Once released (before the leader is reaped), no signal reaches the
    /// group id, which may by then be someone else's. Each forwarded signal
    /// is followed by `SIGCONT`, so a stopped group still gets it.
    @Test func signalsReachTheTargetedGroupUntilReleased() {
        let sent = Notices()
        let forwarding = SecretRunSignalTarget(send: { group, number in sent.sink("\(group) \(number)") })
        #expect(forwarding.target(4242) == nil)
        forwarding.deliver(SIGTERM)
        forwarding.release()
        forwarding.deliver(SIGHUP)
        #expect(sent.all == ["4242 \(SIGTERM)", "4242 \(SIGCONT)"])
    }

    /// A signal before the resume abandons the launch; the group is never
    /// armed, so a second one before the release sends nothing (no SIGCONT
    /// can wake the suspended child).
    @Test func aLaunchInterruptedBeforeItsResumeSignalsNothing() {
        let sent = Notices()
        let forwarding = SecretRunSignalTarget(send: { group, number in sent.sink("\(group) \(number)") })
        forwarding.deliver(SIGINT)
        #expect(forwarding.target(4242) == SIGINT)
        forwarding.deliver(SIGHUP)
        forwarding.release()
        #expect(sent.all.isEmpty)
        #expect(forwarding.interrupted == SIGINT)
    }

    /// `kill(-1, …)` would signal every process rv may signal: a group id of
    /// 1 or less is never targeted.
    @Test func aGroupIdOfOneOrLessIsNeverTargeted() {
        let sent = Notices()
        let forwarding = SecretRunSignalTarget(send: { group, number in sent.sink("\(group) \(number)") })
        for group: pid_t in [1, 0, -7] { #expect(forwarding.target(group) == nil) }
        forwarding.deliver(SIGTERM)
        #expect(sent.all.isEmpty)
    }

    #if os(macOS)
    /// The command gets the default for every signal rv resets, except one
    /// rv inherited ignored (`nohup`, a parent that ignores SIGPIPE).
    @Test func theCommandKeepsEverySignalRvInheritedIgnored() {
        let reset: Set<Int32> = [SIGINT, SIGQUIT, SIGHUP, SIGTERM, SIGTSTP, SIGTTIN, SIGTTOU, SIGPIPE, SIGWINCH, SIGINFO]
        #expect(SecretRunProcess.defaultedSignals(keepIgnored: []).count == reset.count)
        #expect(Set(SecretRunProcess.defaultedSignals(keepIgnored: [])) == reset)
        let kept: Set<Int32> = [SIGHUP, SIGPIPE, SIGTSTP]
        #expect(Set(SecretRunProcess.defaultedSignals(keepIgnored: kept)) == reset.subtracting(kept))
        // What rv reads as inherited ignored covers every signal it resets.
        #expect(Set(SecretRunSignals.forwarded + [SIGTTOU] + SecretRunSignals.untouched) == reset)
    }

    @Test func rvForwardsQuitAsWellAsInterruptTerminateAndHangup() {
        #expect(Set(SecretRunSignals.forwarded) == [SIGINT, SIGQUIT, SIGTERM, SIGHUP])
    }
    #endif

    @Test func waitStatusesMapToShellExitCodes() {
        #expect(SecretRunExit.code(waitStatus: 0) == 0)
        #expect(SecretRunExit.code(waitStatus: 7 << 8) == 7)
        #expect(SecretRunExit.code(waitStatus: SIGINT) == 130)
        #expect(SecretRunExit.code(waitStatus: SIGKILL) == 137)
        #expect(SecretRunExit.code(waitStatus: SIGSEGV | 0x80) == 128 + SIGSEGV)
    }

    @Test func commandsResolveOnAbsolutePathEntriesOrAsPaths() {
        let present: Set<String> = ["/opt/tools/claude", "/work/bin/run.sh", "/usr/bin/env"]
        let exists: (String) -> Bool = { present.contains($0) }
        #expect(SecretRunCommand.resolve("claude", path: "bin:/opt/tools", directory: "/work", isExecutable: exists)
            == "/opt/tools/claude")
        #expect(SecretRunCommand.resolve("run.sh", path: "bin", directory: "/work", isExecutable: exists) == nil)
        #expect(SecretRunCommand.resolve("./bin/run.sh", path: nil, directory: "/work", isExecutable: exists)
            == "/work/bin/run.sh")
        #expect(SecretRunCommand.resolve("env", path: nil, directory: "/", isExecutable: exists) == "/usr/bin/env")
        #expect(SecretRunCommand.resolve("", path: nil, directory: "/", isExecutable: exists) == nil)
    }

    @Test func refusalsUseRunnerExitCodes() {
        #expect(SecretRunRefusal.commandNotFound("x").exitCode == 127)
        #expect(SecretRunRefusal.spawnFailed("x").exitCode == 126)
        #expect(SecretRunRefusal.peerBindingUnavailable.exitCode == 125)
        #expect(SecretRunRefusal.unknownSecret("x").exitCode == 125)
    }
}

/// Serialized: a signal guard is process-wide, so two launches at once
/// would each forward the other's signals.
@Suite("SecretRun launch", .serialized)
struct SecretRunLaunchTests {
    @Test func placeholdersOnlyLeaseRefusesRealValueAndAgentScopedSecrets() throws {
        let fixture = try SecretsFixture(runSecrets)
        defer { fixture.tearDown() }
        let broker = SecretLaunchBroker(
            configDirectory: fixture.directory, resolver: fakeResolver, transport: RecordingUpstream().transport,
            workspace: nil)
        defer { broker.stop() }
        guard case .failure(.realValueDelivery("GH_TOKEN")) =
            broker.lease(names: ["OPENAI_API_KEY", "GH_TOKEN"], agent: nil, placeholdersOnly: true)
        else { Issue.record("environment delivery was staged"); return }
        guard case .failure(.agentScoped(secret: "CODEX_ONLY", agents: ["codex"])) =
            broker.lease(names: ["CODEX_ONLY"], agent: nil, placeholdersOnly: true)
        else { Issue.record("agent-scoped secret was not refused"); return }
        #expect(broker.liveCount == 0)
    }

    @Test func leaseCarriesTheRealValuesOnlyForScrubbing() throws {
        let fixture = try SecretsFixture(runSecrets)
        defer { fixture.tearDown() }
        let broker = SecretLaunchBroker(
            configDirectory: fixture.directory, resolver: fakeResolver, transport: RecordingUpstream().transport,
            workspace: nil)
        defer { broker.stop() }
        let lease = try broker.lease(names: ["OPENAI_API_KEY"], agent: nil, placeholdersOnly: true).get()
        defer { broker.revoke(lease) }
        #expect(lease.realValues == [try #require(SecretValue(realOpenAI))])
        #expect(lease.environment.contains { $0.value == realOpenAI } == false)
        // What rv run strips is built from the definitions staged, not reread from disk.
        #expect(lease.definitions.map(\.name) == ["OPENAI_API_KEY"])
    }

    #if os(macOS) || os(Linux)
    /// The stop a supervisor observed may be followed at once by the
    /// leader's exit. Consuming the stop must not reap that exit: the zombie
    /// is what keeps the group id from being reused before the group kill.
    @Test(.timeLimit(.minutes(1)))
    func consumingAStopNeverReapsAnExitedLeader() throws {
        let pid = try SecretRunProcess.spawnSuspended(
            executable: "/usr/bin/true", arguments: ["true"], environment: [], descriptors: [:]).get()
        #expect(kill(pid, SIGCONT) == 0)
        let observed = bounded(killing: Shared(pid)) {
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0, errno == EINTR {}
            return .success(info.si_code)
        }
        #expect(observed == .success(Int32(CLD_EXITED)))
        #expect(SecretRunProcess.consumeStop(pid) == nil)
        #expect(kill(pid, 0) == 0)  // still an unreaped zombie
        var status: Int32 = 0
        #expect(waitpid(pid, &status, 0) == pid)
    }

    /// A stop does not end the wait for the leader. macOS runners answer a
    /// wait that asked for exits alone with a stop as well, and taking that
    /// for the exit killed the group of a command that had only stopped. A
    /// trace stop still ends it: no signal rv forwards would.
    @Test func aStopDoesNotEndTheWaitForTheLeader() {
        for code in [CLD_EXITED, CLD_KILLED, CLD_DUMPED, CLD_TRAPPED] {
            #expect(SecretRunProcess.endsTheWait(reportCode: Int32(code)))
        }
        for code in [Int32(CLD_STOPPED), Int32(CLD_CONTINUED), 0] {
            #expect(SecretRunProcess.endsTheWait(reportCode: code) == false)
        }
    }

    /// rv started with a standard descriptor closed (`rv run ... <&-`) has
    /// since opened something of its own at that number. "Inherit stdin as
    /// it is" must give the command that number closed, not rv's file.
    @Test(.timeLimit(.minutes(1)))
    func aStandardDescriptorRvOpenedItselfIsClosedInTheCommand() throws {
        let saved = dup(STDIN_FILENO)
        try #require(saved >= 0)
        let own = open("/dev/null", O_RDONLY | O_CLOEXEC)
        try #require(own >= 0)
        // What rv's own open would have left at 0: a close-on-exec descriptor.
        try #require(dup2(own, STDIN_FILENO) == STDIN_FILENO)
        try #require(fcntl(STDIN_FILENO, F_SETFD, FD_CLOEXEC) == 0)
        _ = close(own)
        let spawned = SecretRunProcess.spawnSuspended(
            executable: "/bin/sh", arguments: ["sh", "-c", "if [ -e /dev/fd/0 ]; then exit 7; fi; exit 4"],
            environment: ["PATH=/usr/bin:/bin"],
            descriptors: [STDIN_FILENO: STDIN_FILENO, STDOUT_FILENO: STDOUT_FILENO, STDERR_FILENO: STDERR_FILENO])
        #expect(dup2(saved, STDIN_FILENO) == STDIN_FILENO)
        _ = close(saved)
        let pid = try spawned.get()
        #expect(kill(pid, SIGCONT) == 0)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        #expect(status == 4 << 8, "the command was given rv's own descriptor as its stdin")
    }

    /// A real child stops itself (as Ctrl-Z would stop it): rv takes the
    /// terminal back, stops itself so the shell sees the job stop, hands the
    /// terminal on when continued in the foreground, continues the group,
    /// and takes the terminal back once more when the command exits.
    @Test(.timeLimit(.minutes(1)))
    func aStoppedCommandStopsRvAndGetsTheTerminalBackWhenContinued() {
        let terminal = RecordingTerminal()
        let bound = Shared<pid_t>(0)
        let result = bounded(killing: bound) {
            launchShell("kill -STOP $$; exit 3", terminal: terminal, bound: bound)
        }
        #expect(result == .success(3 << 8))
        #expect(terminal.events == ["hand", "reclaim", "stopSelf", "hand", "reclaim"])
    }

    /// In a pipeline rv shares its group: the command never gets the
    /// terminal, at launch or after a stop, and rv says so once.
    @Test(.timeLimit(.minutes(1)))
    func aCommandSharingRvsGroupNeverGetsTheTerminal() {
        let terminal = RecordingTerminal(shares: true)
        let notices = Notices()
        let bound = Shared<pid_t>(0)
        let result = bounded(killing: bound) {
            launchShell("kill -STOP $$; exit 5", terminal: terminal, bound: bound, notice: notices.sink)
        }
        #expect(result == .success(5 << 8))
        #expect(terminal.events == ["stopSelf"])
        #expect(notices.all.count == 1)
        #expect(notices.all.first?.contains("terminal") == true)
    }

    /// The pipeline's other command joins rv's group after the check
    /// before the spawn: the launch keeps the terminal back without a word
    /// (nothing is written between the spawn and the resume), and rv says
    /// why once it next can, after the command's stop.
    @Test(.timeLimit(.minutes(1)))
    func aGroupSharedOnlyByTheLaunchIsToldAtTheNextHandOff() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ran = directory.appendingPathComponent("ran").path
        let terminal = RecordingTerminal()
        let notices = Notices()
        let bound = Shared<pid_t>(0)
        // Whether the command had run and was stopped as each notice came.
        let afterStop = Shared<[Bool]>([])
        let result = bounded(killing: bound) {
            SecretRunProcess.launch(
                executable: "/bin/sh",
                arguments: ["sh", "-c", "touch \"$1/ran\"; kill -STOP $$; exit 5", "sh", directory.path],
                environment: ["PATH=/usr/bin:/bin"], terminal: terminal, signals: SecretRunSignals(detached: []),
                notice: { line in
                    let stopped = FileManager.default.fileExists(atPath: ran) && isStopped(bound.value)
                    afterStop.set(afterStop.value + [stopped])
                    notices.sink(line)
                }
            ) { group in
                bound.set(group.pgid.rawValue)
                terminal.sharesGroup = true
                return .success(())
            }
        }
        #expect(result == .success(5 << 8))
        #expect(terminal.events == ["stopSelf"])
        #expect(notices.all == [SecretRunJobControl.heldBackNotice])
        #expect(afterStop.value == [true])
    }

    /// rv started as an asynchronous list by a shell without job control
    /// inherits SIGINT ignored: the terminal stays with the script.
    @Test(.timeLimit(.minutes(1)))
    func aCommandFromABackgroundListNeverGetsTheTerminal() {
        let terminal = RecordingTerminal()
        let bound = Shared<pid_t>(0)
        let result = bounded(killing: bound) {
            launchShell(
                "kill -STOP $$; exit 6", terminal: terminal, bound: bound,
                signals: SecretRunSignals(detached: [SIGINT]))
        }
        #expect(result == .success(6 << 8))
        #expect(terminal.events == ["stopSelf"])
    }

    /// The shell gave the terminal to another job while the command ran:
    /// when the command exits, rv leaves it with that job.
    @Test(.timeLimit(.minutes(1)))
    func theTerminalAnotherJobTookIsLeftWithItWhenTheCommandExits() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Another job: a live group of its own that never runs.
        let other = try SecretRunProcess.spawnSuspended(
            executable: "/bin/sleep", arguments: ["sleep", "30"], environment: [], descriptors: [:]).get()
        defer { SecretRunProcess.discard(other) }
        let terminal = RecordingTerminal()
        let go = directory.appendingPathComponent("go").path
        Thread.detachNewThread {
            let deadline = Date().addingTimeInterval(20)
            while terminal.events.contains("hand") == false, Date() < deadline { usleep(5_000) }
            terminal.foreground = other
            let fd = open(go, O_CREAT | O_WRONLY, 0o600)
            if fd >= 0 { _ = close(fd) }
        }
        let bound = Shared<pid_t>(0)
        let result = bounded(killing: bound) {
            launchShell(
                "while [ ! -e \"$1/go\" ]; do sleep 0.05; done; exit 0", directory: directory.path,
                terminal: terminal, bound: bound)
        }
        #expect(result == .success(0))
        #expect(terminal.events == ["hand"])
        #expect(terminal.foreground == other)
    }

    /// A signal that lands after the spawn but before the resume abandons
    /// the launch: the command never runs, the terminal comes back, and its
    /// group is gone.
    @Test(.timeLimit(.minutes(1)))
    func aSignalBeforeTheResumeAbandonsTheLaunch() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let terminal = RecordingTerminal()
        let signals = SecretRunSignals(detached: [])
        let bound = Shared<pid_t>(0)
        let result = bounded(killing: bound) {
            SecretRunProcess.launch(
                executable: "/bin/sh", arguments: ["sh", "-c", "touch \"$1/ran\"", "sh", directory.path],
                environment: ["PATH=/usr/bin:/bin"], terminal: terminal, signals: signals, notice: { _ in }
            ) { group in
                bound.set(group.pgid.rawValue)
                signals.deliver(SIGINT)
                return .success(())
            }
        }
        #expect(result == .success(SIGINT))
        #expect(terminal.events == ["hand", "reclaim"])
        let pgid = bound.value
        #expect(pgid > 1)
        #expect(kill(-pgid, 0) == -1 && errno == ESRCH)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ran").path) == false)
    }

    /// A signal rv receives reaches the command's whole group, even while
    /// the group is stopped (rv continues it after the signal). Delivered to
    /// a detached guard, so nothing here can signal the test runner.
    @Test(.timeLimit(.minutes(1)), arguments: [SIGTERM, SIGQUIT])
    func signalsToRvReachTheCommandsGroupEvenWhenStopped(number: Int32) throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let signals = SecretRunSignals(detached: [])
        let finished = Shared(false)
        // What happened when, for a failure's message: seconds from the
        // start to the command's stop being seen and the signal being
        // delivered (-1: never).
        let began = Date()
        let sent = Shared<Double>(-1)
        onceStopped(markerIn: directory, unless: finished) { _ in
            signals.deliver(number)
            sent.set(Date().timeIntervalSince(began))
        }
        let bound = Shared<pid_t>(0)
        let result = bounded(killing: bound) {
            launchShell(
                stopsAfterMarker + "exit 0", directory: directory.path, terminal: nil, bound: bound, signals: signals)
        }
        let returned = Date().timeIntervalSince(began)
        finished.set(true)
        let status = try #require(result).get()
        let ended = SecretRunExit.code(waitStatus: status)
        // Asked only of a failure: what this kernel tells an exit-only wait.
        let kernel = ended == 128 + number ? "" : exitOnlyWaitOnAStoppedChild()
        #expect(
            ended == 128 + number,
            """
            wait status \(status); the launch returned after \(returned) s; the stopped command was signalled \
            after \(sent.value) s; \(kernel)
            """)
    }

    /// Without a terminal a stop is only waited through: a command another
    /// process stops and continues exits with its own code. Darwin's
    /// `waitid` reports the stop even when not asked for stops; it is never
    /// taken for an exit (which killed the group). The stop is held for
    /// 200 ms, so rv has seen it before the command is continued: that rv
    /// has consumed a stop shows nowhere in the kernel's process info.
    @Test(.timeLimit(.minutes(1)))
    func aCommandStoppedWithoutATerminalIsWaitedThrough() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let finished = Shared(false)
        onceStopped(markerIn: directory, unless: finished) { pid in continueStill(pid, after: 0.2) }
        let bound = Shared<pid_t>(0)
        let result = bounded(killing: bound) {
            launchShell(stopsAfterMarker + "exit 4", directory: directory.path, terminal: nil, bound: bound)
        }
        finished.set(true)
        #expect(result == .success(4 << 8))
    }

    /// rv blocks while a command without a terminal stays stopped, rather
    /// than turning the same stop over and over: a second's stop costs
    /// its supervising thread next to no CPU time.
    @Test(.timeLimit(.minutes(1)))
    func aLongStopWithoutATerminalCostsRvNoCPUTime() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let finished = Shared(false)
        onceStopped(markerIn: directory, unless: finished) { pid in continueStill(pid, after: 1) }
        let bound = Shared<pid_t>(0)
        let spent = Shared<UInt64>(0)
        let result = bounded(killing: bound) {
            let start = threadCPUNanoseconds()
            defer { spent.set(threadCPUNanoseconds() - start) }
            return launchShell(stopsAfterMarker + "exit 4", directory: directory.path, terminal: nil, bound: bound)
        }
        finished.set(true)
        #expect(result == .success(4 << 8))
        // A loop on the stop spins for the whole second; the spawn and a
        // few waits cost milliseconds.
        #expect(spent.value < 250_000_000, "\(spent.value / 1_000_000) ms of CPU time")
    }

    #if os(Linux)
    // Real guards in the test process, on Linux only: on macOS the guard
    // ignores the forwarded signals, which children other suites spawn
    // meanwhile would inherit, so there the same checks run out of process
    // in `rv-run-probe` (`SecretRunProbeTests`), which is macOS-only.

    /// `rv run` opens two guards in turn: one around its capability probe,
    /// one around the launch. The first must put every disposition back,
    /// an ignored one included, or the second sees its own leftovers as
    /// what rv inherited and the command loses `nohup`.
    @Test(.timeLimit(.minutes(1)))
    func aSignalRvInheritedIgnoredStaysIgnoredAcrossTheProbeAndTheLaunch() {
        let previous = signal(SIGHUP, SIG_IGN)
        defer { _ = signal(SIGHUP, previous) }
        let watched = [SIGINT, SIGQUIT, SIGTERM, SIGHUP, SIGTTOU, SIGCHLD]
        let before = watched.map(disposition)
        // Of the signals the guard changes: `inheritedIgnored` also reports
        // the ones it leaves alone (`untouched`), as the test process has them.
        let changed = Set(SecretRunSignals.forwarded + [SIGTTOU])
        let probing = SecretRunSignals()
        #expect(probing.inheritedIgnored.intersection(changed) == [SIGHUP])
        probing.restore()
        #expect(watched.map(disposition) == before)
        let signals = SecretRunSignals()
        defer { signals.restore() }
        #expect(signals.inheritedIgnored.intersection(changed) == [SIGHUP])
        // A hangup while rv waits is ignored, as rv was told to: it is not an interrupt.
        _ = kill(getpid(), SIGHUP)
        usleep(100_000)
        #expect(signals.interrupted == nil)
        let result = SecretRunProcess.launch(
            executable: "/bin/sh", arguments: ["sh", "-c", "kill -HUP $$; exit 4"],
            environment: ["PATH=/usr/bin:/bin"], terminal: nil, signals: signals, notice: { _ in }
        ) { _ in .success(()) }
        #expect(result == .success(4 << 8))
    }

    /// Signals arriving while guards open and close must not wedge the
    /// guard: closing one waits on nothing a delivery holds.
    @Test(.timeLimit(.minutes(2)))
    func guardsOpenAndCloseUnderAStormOfSignals() {
        // A handler, so a signal that lands between two guards is harmless.
        let noted: sig_t = { _ in }
        let previous = signal(SIGQUIT, noted)
        defer { _ = signal(SIGQUIT, previous) }
        let storming = Mutex(true)
        let stormed = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while storming.withLock({ $0 }) {
                _ = kill(getpid(), SIGQUIT)
                usleep(200)
            }
            stormed.signal()
        }
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            for _ in 0..<2_000 {
                let signals = SecretRunSignals()
                _ = signals.target(Int32.max)  // no such group: forwarding sends nothing
                signals.restore()
            }
            finished.signal()
        }
        let done = finished.wait(timeout: .now() + 60)
        storming.withLock { $0 = false }
        #expect(done == .success, "opening and closing guards under signals did not finish")
        _ = stormed.wait(timeout: .now() + 10)
        // `installed` takes the table's lock: not asked of a run that hung.
        #expect(done != .success || SecretRunSignals.installed == false)
    }

    /// Dispositions are process-wide: every guard shares one installation,
    /// which the last one out restores, whichever order they leave in.
    /// While installed, SIGCHLD is default so nothing reaps behind rv.
    @Test func signalGuardsShareOneInstallationThatTheLastOutRestores() {
        let watched = [SIGINT, SIGQUIT, SIGTERM, SIGHUP, SIGTTOU, SIGCHLD]
        let noted: sig_t = { _ in }
        let previousChild = signal(SIGCHLD, noted)
        defer { _ = signal(SIGCHLD, previousChild) }
        let before = watched.map(disposition)
        for lastOut in [0, 1] {
            let guards = [SecretRunSignals(), SecretRunSignals()]
            #expect(SecretRunSignals.installed)
            #expect(isGuarded(SIGINT))
            #expect(disposition(SIGTTOU) == ignoredDisposition)
            #expect(disposition(SIGCHLD) == 0)
            guards[1 - lastOut].restore()
            guards[1 - lastOut].restore()  // idempotent: it does not leave on the other's behalf
            #expect(SecretRunSignals.installed)
            #expect(isGuarded(SIGTERM))
            guards[lastOut].restore()
            #expect(SecretRunSignals.installed == false)
            #expect(watched.map(disposition) == before)
        }
    }
    #endif
    #endif

    /// Every refusal comes before the command could run: a marker it would
    /// write is never written.
    @Test(arguments: [
        (SecretRunRequest(secrets: ["OPENAI_API_KEY"], all: false, command: []), SecretRunRefusal.emptyCommand),
        (SecretRunRequest(secrets: [], all: false, command: ["/bin/sh"]), .noSecretsSelected),
        (SecretRunRequest(secrets: ["NOPE"], all: false, command: ["/bin/sh"]), .unknownSecret("NOPE")),
        (SecretRunRequest(secrets: ["GH_TOKEN"], all: false, command: ["/bin/sh"]), .realValueDelivery("GH_TOKEN")),
        (SecretRunRequest(secrets: ["OPENAI_API_KEY"], all: false, command: ["no-such-command-rv"]),
         .commandNotFound("no-such-command-rv")),
    ])
    func refusedLaunchesNeverStartTheCommand(request: SecretRunRequest, refusal: SecretRunRefusal) throws {
        let fixture = try SecretsFixture(runSecrets)
        defer { fixture.tearDown() }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var request = request
        if request.command == ["/bin/sh"] { request.command += ["-c", "touch ran"] }
        let result = executed(request, context: context(fixture, directory: directory, peers: .alwaysMember))
        #expect(result == .failure(refusal))
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ran").path) == false)
    }

    /// The probe is the real spawn and the given peer check: a check that
    /// calls everything a member, or answers nothing, binds nothing. Where
    /// no no-window spawn exists the probe cannot even start.
    @Test func capabilityProbeRefusesAPeerCheckThatBindsNothing() {
        let unavailable: SecretRunRefusal? = SecretRunProcess.isAvailable ? .peerBindingUnavailable : .spawnUnavailable
        #expect(SecretRunCapability.check(.alwaysMember) == unavailable)
        #expect(SecretRunCapability.check(.neverAnswers) == unavailable)
        #if os(macOS) || os(Linux)
        // The kernel check (libproc, /proc) binds here; elsewhere it is whatever that platform offers.
        #expect(SecretRunCapability.check(.runtime) == nil)
        #endif
    }

    /// Linux today: the real capability check refuses in one line, exit
    /// 125, and nothing runs or resolves.
    @Test(.enabled(if: SecretRunProcess.isAvailable == false))
    func aHostWithoutASuspendedSpawnRefusesInOneLine() throws {
        let fixture = try SecretsFixture(runSecrets)
        defer { fixture.tearDown() }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = SecretRunRequest(secrets: ["OPENAI_API_KEY"], all: false, command: ["/bin/sh", "-c", "touch ran"])
        let result = executed(request, context: context(
            fixture, directory: directory, peers: .runtime, capability: SecretRunCapability.check))
        #expect(result == .failure(.spawnUnavailable))
        #expect(SecretRunRefusal.spawnUnavailable.message.contains("\n") == false)
        #expect(SecretRunRefusal.spawnUnavailable.exitCode == 125)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ran").path) == false)
        #expect(fixture.auditText.isEmpty)
    }

    @Test(arguments: [SecretRunRefusal.peerBindingUnavailable, .spawnUnavailable])
    func anIncapableHostRefusesBeforeAnythingResolves(refusal: SecretRunRefusal) throws {
        let fixture = try SecretsFixture(runSecrets)
        defer { fixture.tearDown() }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = SecretRunRequest(secrets: ["OPENAI_API_KEY"], all: false, command: ["/bin/sh", "-c", "touch ran"])
        let result = executed(request, context: context(
            fixture, directory: directory, peers: .runtime, capability: { _ in refusal }))
        #expect(result == .failure(refusal))
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ran").path) == false)
        #expect(fixture.auditText.isEmpty)
    }

    /// If binding fails after the spawn, the suspended child is killed
    /// before it runs, its group is gone, and the launch fails.
    @Test(.enabled(if: SecretRunProcess.isAvailable), .timeLimit(.minutes(1)))
    func aFailedBindKillsTheSuspendedChildBeforeItRuns() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bound = Mutex<pid_t>(0)
        let result = SecretRunProcess.launch(
            executable: "/bin/sh", arguments: ["sh", "-c", "touch \"$1/ran\"", "sh", directory.path],
            environment: ["PATH=/usr/bin:/bin"], manageTerminal: false, signals: SecretRunSignals(detached: []),
            notice: { _ in }
        ) { group in
            bound.withLock { $0 = group.pgid.rawValue }
            return .failure(.bindFailed("test"))
        }
        #expect(result == .failure(.bindFailed("test")))
        let pgid = bound.withLock { $0 }
        #expect(pgid > 1)
        #expect(kill(-pgid, 0) == -1 && errno == ESRCH)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ran").path) == false)
    }

    /// The real spawn and kernel peer check: the child leads its own group,
    /// sees only a placeholder, spends it through the gateway, and the
    /// gateway is gone once it exits.
    @Test(.enabled(if: hostRunsSecretRun), .timeLimit(.minutes(1)))
    func commandSeesPlaceholdersLeadsItsGroupAndSpendsThroughTheGateway() throws {
        let fixture = try SecretsFixture(runSecrets)
        defer { fixture.tearDown() }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let upstream = RecordingUpstream(status: 200)
        let notices = Notices()
        let script = """
            env > "$1/env"; ps -o pgid= -p $$ | tr -d ' ' > "$1/pgid"; echo $$ > "$1/pid"
            /usr/bin/curl -s --max-time 10 --noproxy '*' -o /dev/null -w '%{http_code}' \
              -H "Authorization: Bearer $OPENAI_API_KEY" "$OPENAI_BASE_URL/models" > "$1/status"
            exit 7
            """
        let request = SecretRunRequest(
            secrets: ["OPENAI_API_KEY"], all: false, command: ["/bin/sh", "-c", script, "sh", directory.path])
        let bound = Shared<pid_t>(0)
        let run = context(
            fixture, directory: directory, peers: .runtime, capability: SecretRunCapability.check,
            transport: upstream.transport, notices: notices,
            environment: [
                "PATH": "/usr/bin:/bin", "KEEP": "1", "OPENAI_API_KEY": realOpenAI, "FAKE_OPENAI": realOpenAI,
                "DOTENV_COPY": realOpenAI,
            ], bound: bound)
        let result = bounded(killing: bound) { executed(request, context: run) }
        #expect(result == .success(7))

        func read(_ name: String) -> String {
            let text = (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)) ?? ""
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let environment = read("env")
        #expect(environment.contains("OPENAI_API_KEY=sk-rvph_"))
        #expect(environment.contains("REAL") == false)
        #expect(environment.contains("FAKE_OPENAI") == false)
        #expect(environment.contains("DOTENV_COPY") == false)
        #expect(notices.all.contains { $0.contains("DOTENV_COPY") && $0.contains(realOpenAI) == false })
        #expect(environment.contains("KEEP=1"))
        #expect(read("pid").isEmpty == false)
        #expect(read("pgid") == read("pid"))
        #expect(read("status") == "200")
        #expect(upstream.requests.first?.headers["authorization"] == "Bearer \(realOpenAI)")
        #expect(notices.all.contains { $0.contains("Not a sandbox") })

        let baseURL = environment.split(separator: "\n").first { $0.hasPrefix("OPENAI_BASE_URL=") }
        let port = try #require(baseURL.flatMap { URL(string: String($0.dropFirst("OPENAI_BASE_URL=".count)))?.port })
        #expect(loopbackAccepts(port: port) == false)
    }

    @Test(.enabled(if: hostRunsSecretRun), .timeLimit(.minutes(1)))
    func signalExitsAreReportedAndLeftoverGroupMembersKilled() throws {
        let fixture = try SecretsFixture(runSecrets)
        defer { fixture.tearDown() }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = SecretRunRequest(
            secrets: ["OPENAI_API_KEY"], all: false,
            command: ["/bin/sh", "-c", "sleep 30 & echo $! > \"$1/bg\"; kill -TERM $$", "sh", directory.path])
        let bound = Shared<pid_t>(0)
        let run = context(fixture, directory: directory, peers: .runtime, bound: bound)
        let result = bounded(killing: bound) { executed(request, context: run) }
        #expect(result == .success(128 + SIGTERM))
        let text = try String(contentsOf: directory.appendingPathComponent("bg"), encoding: .utf8)
        let leftover = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        // Killed with the group; it answers until launchd reaps it, which
        // a loaded machine may take a while to do.
        let deadline = Date().addingTimeInterval(20)
        while kill(leftover, 0) == 0, Date() < deadline { usleep(20_000) }
        #expect(kill(leftover, 0) == -1 && errno == ESRCH)
    }

    /// `--all` names what it passes over, and the command inherits none of
    /// it: not the variables those secrets would set, not the variable a
    /// host-environment source reads.
    @Test(.enabled(if: hostRunsSecretRun), .timeLimit(.minutes(1)))
    func allKeepsSkippedSecretsOutOfTheCommandsEnvironment() throws {
        let fixture = try SecretsFixture(runSecrets)
        defer { fixture.tearDown() }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let notices = Notices()
        let request = SecretRunRequest(
            secrets: [], all: true, command: ["/bin/sh", "-c", "env > \"$1/env\"", "sh", directory.path])
        let bound = Shared<pid_t>(0)
        let run = context(
            fixture, directory: directory, peers: .runtime, notices: notices,
            environment: [
                "PATH": "/usr/bin:/bin", "KEEP": "1", "GH_TOKEN": "ghp_realtoken", "FAKE_GH": "ghp_realtoken",
                "CODEX_ONLY": "sk-codex-real", "CODEX_BASE_URL": "https://real.example.com",
            ], bound: bound)
        let result = bounded(killing: bound) { executed(request, context: run) }
        #expect(result == .success(0))
        let environment = try String(contentsOf: directory.appendingPathComponent("env"), encoding: .utf8)
        for name in ["GH_TOKEN=", "FAKE_GH=", "CODEX_ONLY=", "CODEX_BASE_URL="] {
            #expect(environment.split(separator: "\n").contains { $0.hasPrefix(name) } == false)
        }
        #expect(environment.contains("KEEP=1"))
        for name in ["GH_TOKEN", "CODEX_ONLY"] {
            #expect(notices.all.contains {
                $0.contains("not staging \(name)") && $0.contains("removed from the command's environment")
            })
        }
    }

    /// A Ctrl-C while rv probes the host lands in rv's guard, not in the
    /// default action that would leave the suspended probe child behind:
    /// rv reports it as the exit code and starts nothing. The guard is the
    /// one `execute` opens for the probe, detached, and the signal is
    /// delivered to it while the probe runs.
    @Test(.enabled(if: SecretRunProcess.isAvailable), .timeLimit(.minutes(1)))
    func anInterruptDuringTheCapabilityProbeEndsTheRunBeforeAnythingResolves() throws {
        let fixture = try SecretsFixture(runSecrets)
        defer { fixture.tearDown() }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let opened = Shared<SecretRunSignals?>(nil)
        let opening: @Sendable () -> SecretRunSignals = {
            let signals = SecretRunSignals(detached: [])
            opened.set(signals)
            return signals
        }
        let probed = Notices()
        let interrupting: @Sendable (GatewayPeerCheck) -> SecretRunRefusal? = { _ in
            probed.sink("guarded=\(opened.value != nil)")
            opened.value?.deliver(SIGINT)
            return nil
        }
        let request = SecretRunRequest(secrets: ["OPENAI_API_KEY"], all: false, command: ["/bin/sh", "-c", "touch ran"])
        let result = executed(request, context: context(
            fixture, directory: directory, peers: .runtime, capability: interrupting, signals: opening))
        #expect(probed.all == ["guarded=true"])
        #expect(result == .success(128 + SIGINT))
        #expect(SecretRunSignals.installed == false)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ran").path) == false)
        #expect(fixture.auditText.isEmpty)
    }
}

#if os(macOS) || os(Linux)
/// Stands in for rv's terminal: models which group holds the foreground and
/// records what `supervise` asks of it. rv never stops itself here.
private final class RecordingTerminal: SecretRunTerminalControl, Sendable {
    private struct State {
        var events: [String] = []
        var foreground = getpgrp()
        var shares = false
    }

    private let state = Mutex(State())

    init(shares: Bool = false) {
        state.withLock { $0.shares = shares }
    }

    var events: [String] { state.withLock { $0.events } }

    /// Whether rv's group holds another job (a pipeline); a test sets it
    /// to play a pipeline that forms during the launch.
    var sharesGroup: Bool {
        get { state.withLock { $0.shares } }
        set { state.withLock { $0.shares = newValue } }
    }

    /// The terminal's foreground group; a test sets it to play the shell.
    var foreground: pid_t {
        get { state.withLock { $0.foreground } }
        set { state.withLock { $0.foreground = newValue } }
    }

    var rvInForeground: Bool { foreground == getpgrp() }
    var foregroundGroup: pid_t? { foreground }

    func hand(to group: pid_t) -> Bool {
        state.withLock {
            $0.events.append("hand")
            $0.foreground = group
        }
        return true
    }

    func reclaim() {
        state.withLock {
            $0.events.append("reclaim")
            $0.foreground = getpgrp()
        }
    }

    func stopSelf() { state.withLock { $0.events.append("stopSelf") } }
}

/// `sh -c script sh directory` launched with a detached guard by default,
/// recording its group in `bound`.
private func launchShell(
    _ script: String, directory: String = "/", terminal: (any SecretRunTerminalControl)?, bound: Shared<pid_t>,
    signals: SecretRunSignals = SecretRunSignals(detached: []), notice: (String) -> Void = { _ in }
) -> Result<Int32, SecretRunRefusal> {
    SecretRunProcess.launch(
        executable: "/bin/sh", arguments: ["sh", "-c", script, "sh", directory],
        environment: ["PATH=/usr/bin:/bin"], terminal: terminal, signals: signals, notice: notice
    ) { group in
        bound.set(group.pgid.rawValue)
        return .success(())
    }
}

/// The handler installed for `number`, as a number: 0 is `SIG_DFL`.
private func disposition(_ number: Int32) -> Int {
    var action = sigaction()
    _ = sigaction(number, nil, &action)
    #if canImport(Darwin)
    return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
    #else
    return unsafeBitCast(action.__sigaction_handler.sa_handler, to: Int.self)
    #endif
}

private let ignoredDisposition = unsafeBitCast(SIG_IGN as sig_t?, to: Int.self)

/// CPU time the calling thread has used so far, in nanoseconds.
private func threadCPUNanoseconds() -> UInt64 {
    var now = timespec()
    _ = clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now)
    return UInt64(now.tv_sec) * 1_000_000_000 + UInt64(now.tv_nsec)
}

/// The start of a `launchShell` script that, once running, writes its pid
/// to `pid` in the directory and stops itself.
private let stopsAfterMarker = "echo $$ > \"$1/pid.tmp\"; mv \"$1/pid.tmp\" \"$1/pid\"; kill -STOP $$; "

/// On a thread of its own: once the command has written `pid` in
/// `directory` (so it has run) and is stopped, calls `action` with its pid,
/// unless `finished` was set first. Waits on those two states, for at most
/// 20 seconds, after which the test's `bounded` ends the launch.
private func onceStopped(
    markerIn directory: URL, unless finished: Shared<Bool>, _ action: @escaping @Sendable (pid_t) -> Void
) {
    let marker = directory.appendingPathComponent("pid").path
    Thread.detachNewThread {
        let deadline = Date().addingTimeInterval(20)
        var pid: pid_t = 0
        while pid == 0, finished.value == false, Date() < deadline {
            let text = (try? String(contentsOfFile: marker, encoding: .utf8)) ?? ""
            pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            if pid == 0 { usleep(5_000) }
        }
        while isStopped(pid) == false, finished.value == false, Date() < deadline { usleep(5_000) }
        guard pid > 1, isStopped(pid), finished.value == false else { return }
        action(pid)
    }
}

/// Continues `pid` once `seconds` have passed, if it is still stopped (rv
/// killed its group otherwise, and the pid is no longer the command's).
private func continueStill(_ pid: pid_t, after seconds: Double) {
    usleep(useconds_t(seconds * 1_000_000))
    if isStopped(pid) { _ = kill(pid, SIGCONT) }
}

/// Whether rv's guard holds `number`: ignored and read from a signal source
/// on macOS; a handler on Linux, which drops ignored signals unread.
private func isGuarded(_ number: Int32) -> Bool {
    #if os(macOS)
    disposition(number) == ignoredDisposition
    #else
    disposition(number) != 0 && disposition(number) != ignoredDisposition
    #endif
}

/// Whether `pid` is stopped (`SSTOP` in `<sys/proc.h>`; `T` in `stat`).
/// What `waitid` answers, about a child that has stopped itself, to a wait
/// that asks for exits alone. For a failure's message.
private func exitOnlyWaitOnAStoppedChild() -> String {
    guard case .success(let pid) = SecretRunProcess.spawnSuspended(
        executable: "/bin/sh", arguments: ["sh", "-c", "kill -STOP $$; exit 0"],
        environment: ["PATH=/usr/bin:/bin"], descriptors: [:])
    else { return "no child to ask waitid about" }
    defer { SecretRunProcess.discard(pid) }
    guard kill(pid, SIGCONT) == 0 else { return "the child asked about could not be resumed" }
    // Not the spawn suspension: the stop the script gives itself.
    usleep(200_000)
    let deadline = Date().addingTimeInterval(10)
    while isStopped(pid) == false, Date() < deadline { usleep(10_000) }
    guard isStopped(pid) else { return "the child asked about never stopped" }
    var info = siginfo_t()
    errno = 0
    let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG)
    let failure = errno
    return """
        waitid(WEXITED | WNOWAIT | WNOHANG) on a stopped child returned \(result) with errno \(failure), \
        si_pid \(info.si_pid), si_code \(info.si_code), si_status \(info.si_status)
        """
}

private func isStopped(_ pid: pid_t) -> Bool {
    #if os(macOS)
    guard pid > 1, case .found(let info) = ProcessGroupRecovery.lookup(pid) else { return false }
    return info.pbi_status == 4
    #else
    guard pid > 1, case .value(let bytes) = ProcFSReader.file("/proc/\(pid)/stat"),
        let stat = ProcFSParse.stat(bytes)
    else { return false }
    return stat.state == UInt8(ascii: "T")
    #endif
}
#endif

/// Whether anything listens on 127.0.0.1:`port`.
private func loopbackAccepts(port: Int) -> Bool {
    #if canImport(Darwin)
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    #else
    let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var address = sockaddr_in()
    #if canImport(Darwin)
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(port).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}

/// `SecretRun.execute`, with a refusal as a value to compare.
private func executed(_ request: SecretRunRequest, context: SecretRunContext) -> Result<Int32, SecretRunRefusal> {
    Result { () throws(SecretRunRefusal) in try SecretRun.execute(request, context: context) }
}
