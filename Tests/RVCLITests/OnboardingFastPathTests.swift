#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVPolicy
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets

@Suite("onboarding fast path")
struct OnboardingFastPathTests {
    @Test func knownDefaultsCoverWellKnownNames() {
        for name in ["OPENAI_API_KEY", "ANTHROPIC_API_KEY", "STRIPE_SECRET_KEY", "GITHUB_TOKEN", "GH_TOKEN"] {
            let known = KnownSecretDefaults.gateway(for: name)
            #expect(known != nil, "missing defaults for \(name)")
            guard let known else { continue }
            let url = URL(string: known.upstream)
            #expect(url?.scheme == "https")
            #expect(SecretsConfiguration.isVariableName(known.baseURLEnv))
            #expect(known.baseURLEnv != name)
        }
        #expect(KnownSecretDefaults.gateway(for: "ACME_KEY") == nil)
    }

    @Test func knownDefaultsSurviveSecretsValidation() throws {
        // Every curated default must decode as a real gateway delivery.
        for name in ["OPENAI_API_KEY", "ANTHROPIC_API_KEY", "STRIPE_SECRET_KEY", "GITHUB_TOKEN", "GH_TOKEN"] {
            guard let known = KnownSecretDefaults.gateway(for: name) else {
                Issue.record("missing defaults for \(name)")
                continue
            }
            let document = """
                {"version": 1, "secrets": [{"name": "\(name)",
                  "source": {"keychain": {"service": "rv.secrets", "account": "\(name)"}},
                  "delivery": {"gateway": {"upstream": "\(known.upstream)",
                    "baseURLEnv": "\(known.baseURLEnv)", "placeholderPrefix": "\(known.placeholderPrefix)"}}}]}
                """
            let decoded = SecretsConfiguration.decode(Data(document.utf8))
            _ = try decoded.get()
        }
    }

    @Test func definitionForSetPrefersExplicitFlags() {
        let explicit = SecretsRun.definitionForSet(
            name: "OPENAI_API_KEY", isNew: true, gateway: "https://proxy.example.com",
            baseURLEnv: "PROXY_URL", placeholderPrefix: "", environment: false)
        #expect(explicit.definition == .gateway(
            upstream: "https://proxy.example.com", baseURLEnv: "PROXY_URL", placeholderPrefix: ""))
        #expect(explicit.note == nil)
        let weaker = SecretsRun.definitionForSet(
            name: "OPENAI_API_KEY", isNew: true, gateway: nil, baseURLEnv: nil,
            placeholderPrefix: "", environment: true)
        #expect(weaker.definition == .environment)
        #expect(weaker.note == nil)
    }

    @Test func definitionForSetInfersOnlyForNewKnownSecrets() throws {
        let inferred = SecretsRun.definitionForSet(
            name: "OPENAI_API_KEY", isNew: true, gateway: nil, baseURLEnv: nil,
            placeholderPrefix: "", environment: false)
        let modelAPI = try #require(GatewayAllowance("GET,POST /v1/**"))
        #expect(inferred.definition == .gateway(
            upstream: "https://api.openai.com/v1", baseURLEnv: "OPENAI_BASE_URL",
            placeholderPrefix: "sk-", allow: [modelAPI]))
        #expect(inferred.note?.contains("known defaults") == true)
        #expect(inferred.note?.contains("Allowed: GET,POST /v1/**.") == true)
        let prefixed = SecretsRun.definitionForSet(
            name: "GITHUB_TOKEN", isNew: true, gateway: nil, baseURLEnv: nil,
            placeholderPrefix: "ghp-", environment: false)
        #expect(prefixed.definition == .gateway(
            upstream: "https://api.github.com", baseURLEnv: "GITHUB_API_URL",
            placeholderPrefix: "ghp-", allow: [.preset(.githubRead)]))
        // An explicit --allow replaces the curated rules, so a user can widen them.
        let widened = SecretsRun.definitionForSet(
            name: "GITHUB_TOKEN", isNew: true, gateway: nil, baseURLEnv: nil,
            placeholderPrefix: "", environment: false, allow: [.preset(.githubRead), modelAPI])
        #expect(widened.definition == .gateway(
            upstream: "https://api.github.com", baseURLEnv: "GITHUB_API_URL",
            placeholderPrefix: "", allow: [.preset(.githubRead), modelAPI]))
        #expect(widened.note?.contains("Allowed:") == false)
        let existing = SecretsRun.definitionForSet(
            name: "OPENAI_API_KEY", isNew: false, gateway: nil, baseURLEnv: nil,
            placeholderPrefix: "", environment: false)
        #expect(existing.definition == nil)
        #expect(existing.note == nil)
        let unknown = SecretsRun.definitionForSet(
            name: "ACME_KEY", isNew: true, gateway: nil, baseURLEnv: nil,
            placeholderPrefix: "", environment: false)
        #expect(unknown.definition == nil)
        #expect(unknown.note == nil)
    }

    @Test func inferredDefinitionStoresAGatewaySecret() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let resolved = SecretsRun.definitionForSet(
            name: "OPENAI_API_KEY", isNew: true, gateway: nil, baseURLEnv: nil,
            placeholderPrefix: "", environment: false)
        let text = try SecretsRun.set(
            name: "OPENAI_API_KEY", value: Data("sk-test".utf8), definition: resolved.definition,
            agents: [], description: nil, environment: environment).get()
        #expect(text.contains("gateway"))
        let reloaded = try SecretsRun.configuration(environment).get()
        guard case .gateway(let binding) = reloaded.secret(named: "OPENAI_API_KEY")?.delivery else {
            Issue.record("inferred secret is not gateway-delivered")
            return
        }
        #expect(binding.upstream.absoluteString == "https://api.openai.com/v1")
        #expect(binding.baseURLEnv == "OPENAI_BASE_URL")
    }

    @Test func fixLineNamesTheNextCommandPerStatus() {
        func row(status: String, name: String = "github") -> MCPInventoryReport.Row {
            MCPInventoryReport.Row(
                host: "cursor", scope: "user", configPath: "/tmp/mcp.json", name: name, status: status,
                command: "npx", environmentNames: [], headerNames: [], plaintextCredentials: [],
                governedServer: nil)
        }
        #expect(MCPReview.fixLine(status: .bypass, row: row(status: "bypass"))?
            .contains("rv mcp add cursor --server") == true)
        #expect(MCPReview.fixLine(status: .unreviewed, row: row(status: "unreviewed"))?
            .contains("rv mcp add cursor --server") == true)
        #expect(MCPReview.fixLine(status: .dangling, row: row(status: "dangling"))?.contains("--undo") == true)
        #expect(MCPReview.fixLine(status: .blocked, row: row(status: "blocked"))?.contains("\"blocked\"") == true)
        #expect(MCPReview.fixLine(status: .governed, row: row(status: "governed")) == nil)
        #expect(MCPReview.fixLine(status: .direct, row: row(status: "direct")) == nil)
        #expect(MCPReview.fixLine(status: .disabled, row: row(status: "disabled")) == nil)
    }

    @Test func fixLineEscapesAHostileServerName() throws {
        let row = MCPInventoryReport.Row(
            host: "cursor", scope: "user", configPath: "/tmp/mcp.json",
            name: "\u{1B}[2J\u{1B}[Howned", status: "unreviewed", command: "npx",
            environmentNames: [], headerNames: [], plaintextCredentials: [], governedServer: nil)
        let fix = try #require(MCPReview.fixLine(status: .unreviewed, row: row))
        #expect(fix.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(fix.contains("rv mcp add cursor --server"))
    }

    @Test func fixLineKeepsShellExpansionsInert() throws {
        let row = MCPInventoryReport.Row(
            host: "cursor", scope: "user", configPath: "/tmp/mcp.json",
            name: "$(touch pwned)`id`", status: "unreviewed", command: "npx",
            environmentNames: [], headerNames: [], plaintextCredentials: [], governedServer: nil)
        let fix = try #require(MCPReview.fixLine(status: .unreviewed, row: row))
        // Inside the double quotes the expansion must be backslash-escaped.
        #expect(fix.contains("\\$(touch pwned)\\`id\\`"))
    }

    @Test func checkTextShowsFixLinesForFailingRows() {
        let report = MCPInventoryReport(
            servers: 0, direct: 0, blocked: 0, integrity: "none",
            integrityProblem: "mcp.json was edited outside rv",
            rows: [
                MCPInventoryReport.Row(
                    host: "cursor", scope: "user", configPath: "/tmp/mcp.json", name: "gh",
                    status: "unreviewed", command: "npx", environmentNames: [], headerNames: [],
                    plaintextCredentials: [], governedServer: nil),
            ],
            problems: [])
        let text = MCPReview.checkText(report, home: URL(fileURLWithPath: "/tmp/home"))
        #expect(text.contains("Fix: `rv mcp add cursor --server"))
        #expect(text.contains("Fix: run `rv mcp trust`; it shows every server, host and range before you sign"))
    }

    @Test func onboardImportsAndRoutesInOneStep() async throws {
        let fixture = MCPCommandTests.Fixture()
        try fixture.write(
            ".cursor/mcp.json",
            #"{"mcpServers": {"github": {"command": "npx", "args": ["-y", "srv"], "env": {"GITHUB_TOKEN": "ghp_testtoken"}}}}"#)
        let rv = fixture.home.appendingPathComponent("bin/rv")
        try FileManager.default.createDirectory(at: rv.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = FileManager.default.createFile(atPath: rv.path, contents: Data())
        let onboarded = try await MCPRun.onboard(
            host: .cursor, names: [], project: nil, dryRun: false,
            rvPath: rv.path, environment: fixture.environment()).get()
        #expect(onboarded.contains("import github"))
        #expect(onboarded.contains("routed through rv: github"))
        let configuration = try MCPRun.configuration(fixture.environment()).get()
        #expect(configuration.toolMode == .search)
        let report = MCPRun.report(
            fixture.environment(), project: nil, configuration: configuration, rvExecutable: rv.path)
        // E3: onboarded local servers are sealed, so serve will start them.
        #expect(configuration.server(named: "github")?.sandbox == MCPSandboxPolicy(network: false, hosts: ["registry.npmjs.org"]))
        #expect(report.problems.contains { $0.message.contains("has no sandbox") } == false)
        if MCPSandbox.enforced == false {
            #expect(report.problems.contains { $0.message == MCPPlatformSupport.sandboxUnenforced(server: "github") })
        }
    }

    /// E3: without a terminal, onboard fails at once with one line and the
    /// command to run yourself; it reads no host config and writes nothing.
    @Test func onboardWithoutATerminalFailsFastAndWritesNothing() async throws {
        let fixture = MCPCommandTests.Fixture()
        try fixture.write(".cursor/mcp.json", #"{"mcpServers": {"github": {"command": "npx"}}}"#)
        let asked = Mutex(false)
        var environment = fixture.environment(presence: UserPresence { _, _ in
            asked.withLock { $0 = true }
            return .confirmed(method: "test")
        })
        environment.hasTerminal = { false }
        let result = await MCPRun.onboard(
            host: .cursor, names: [], project: nil, dryRun: false, rvPath: "/bin/rv", environment: environment)
        guard case .failure(let failure) = result else {
            Issue.record("onboard ran without a terminal")
            return
        }
        #expect(failure.message == "✕ needs you at your own terminal, and this process has no terminal; nothing was imported\n> rv mcp onboard --host cursor")
        #expect(asked.withLock { $0 } == false)
        #expect(FileManager.default.fileExists(atPath: fixture.config.appendingPathComponent("mcp.json").path) == false)
        #expect(fixture.text(".cursor/mcp.json").contains("rv mcp serve") == false)
        // A dry run needs no one present, so it still works.
        let dry = await MCPRun.onboard(
            host: .cursor, names: [], project: nil, dryRun: true, rvPath: "/bin/rv", environment: environment)
        #expect((try? dry.get())?.contains("dry run") == true)
    }

    /// E3: trust without a terminal fails before reading mcp.json or using a key.
    @Test func trustWithoutATerminalFailsFastAndSignsNothing() async throws {
        let fixture = MCPCommandTests.Fixture()
        try fixture.write(".config/rv/mcp.json", #"{"version":1,"servers":[{"name":"wax","command":"wax-mcp"}]}"#)
        let keyUsed = Mutex(false)
        let signing = MCPApprovalSigning(
            status: { keyUsed.withLock { $0 = true }; return .enrolled },
            mac: { _, _, _ in keyUsed.withLock { $0 = true }; return nil },
            verify: { _, _, _ in keyUsed.withLock { $0 = true }; return .noKey })
        var environment = fixture.environment(approvalSigning: signing)
        environment.hasTerminal = { false }
        let result = await MCPRun.trust(environment: environment, show: { _ in Issue.record("trust showed a review") })
        guard case .failure(let failure) = result else {
            Issue.record("trust ran without a terminal")
            return
        }
        #expect(failure.message == "✕ needs you at your own terminal, and this process has no terminal; nothing was signed\n> rv mcp trust")
        #expect(keyUsed.withLock { $0 } == false)
        #expect(FileManager.default.fileExists(atPath: fixture.config.appendingPathComponent(MCPIntegrity.fileName).path) == false)
    }

    @Test func onboardDryRunWritesNothing() async throws {
        let fixture = MCPCommandTests.Fixture()
        try fixture.write(
            ".cursor/mcp.json", #"{"mcpServers": {"github": {"command": "npx"}}}"#)
        let dry = try await MCPRun.onboard(
            host: .cursor, names: [], project: nil, dryRun: true,
            rvPath: "/bin/rv", environment: fixture.environment()).get()
        #expect(dry.contains("dry run"))
        #expect(FileManager.default.fileExists(atPath: fixture.config.appendingPathComponent("mcp.json").path) == false)
        #expect(fixture.text(".cursor/mcp.json").contains("rv mcp serve") == false)
    }

    @Test func importPreservesAnExistingToolMode() async throws {
        let fixture = MCPCommandTests.Fixture()
        try fixture.write(
            ".cursor/mcp.json", #"{"mcpServers": {"one": {"command": "a"}, "two": {"command": "b"}}}"#)
        _ = try await MCPRun.importServers(
            host: .cursor, names: ["one"], project: nil, dryRun: false,
            environment: fixture.environment(), toolModeForFreshConfig: .search, show: { _ in }).get()
        #expect(try MCPRun.configuration(fixture.environment()).get().toolMode == .search)
        // Second import into the now-populated config must not flip an
        // operator-chosen mode back.
        _ = try await MCPRun.importServers(
            host: .cursor, names: ["two"], project: nil, dryRun: false,
            environment: fixture.environment(), toolModeForFreshConfig: .direct, show: { _ in }).get()
        #expect(try MCPRun.configuration(fixture.environment()).get().toolMode == .search)
    }
}
