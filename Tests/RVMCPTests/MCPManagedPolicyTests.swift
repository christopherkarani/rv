import Foundation
import RVIsolation
import RVPolicy
import Synchronization
import Testing
@testable import RVMCP
@testable import RVSecrets

@Suite("MCP under organization policy")
struct MCPManagedPolicyTests {
    private func organization(_ json: String) throws -> ManagedPolicy {
        try ManagedPolicy.decode(Data(json.utf8)).get()
    }

    @Test func organizationOnlyTightensToolDecisions() throws {
        var configuration = MCPConfiguration(
            defaultDecision: .allow,
            servers: [MCPServerDefinition(name: "github", command: "gh-mcp", tools: MCPToolPolicy(allow: ["*"], deny: ["merge_*"]))])
        let github = try #require(configuration.server(named: "github"))
        configuration.managed = try organization("""
            {"version": 1, "mcp": {"deny": ["*/delete_*"], "ask": ["github/create_*"], "allow": ["github/merge_*"]}}
            """)
        #expect(configuration.decision(server: github, tool: "delete_repo") == .deny)
        #expect(configuration.decision(server: github, tool: "create_issue") == .ask)
        #expect(configuration.decision(server: github, tool: "merge_pr") == .deny)
        #expect(configuration.decision(server: github, tool: "get_issue") == .allow)

        configuration.managed = try organization(#"{"version": 1, "mcp": {"defaultDecision": "ask", "allow": ["*/get_*"]}}"#)
        #expect(configuration.decision(server: github, tool: "list_prs") == .ask)
        #expect(configuration.decision(server: github, tool: "get_issue") == .allow)
    }

    @Test func blockedAndDirectFollowTheOrganization() throws {
        var configuration = MCPConfiguration(
            servers: [MCPServerDefinition(name: "shell-exec", command: "sh-mcp")], direct: ["hosted"])
        configuration.managed = try organization(#"{"version": 1, "mcp": {"blocked": ["shell-*"], "allowDirect": false}}"#)
        func entry(_ name: String, command: String = "x") -> MCPHostEntry {
            MCPHostEntry(
                host: .cursor, scope: .user, configPath: "~/.cursor/mcp.json", name: name,
                transport: .stdio(command: command, args: []))
        }
        #expect(MCPInventoryRow.status(entry("shell-exec"), configuration: configuration, rvExecutable: "/usr/bin/rv") == .blocked)
        #expect(MCPInventoryRow.status(entry("hosted"), configuration: configuration, rvExecutable: "/usr/bin/rv") == .unreviewed)
        let remote = MCPHostEntry(
            host: .cursor, scope: .user, configPath: "~/.cursor/mcp.json", name: "hosted",
            transport: .remote(url: "https://mcp.example.com/mcp"))
        #expect(MCPInventoryRow.status(remote, configuration: configuration, rvExecutable: "/usr/bin/rv") == .unreviewed)
        configuration.managed = nil
        #expect(MCPInventoryRow.status(entry("hosted"), configuration: configuration, rvExecutable: "/usr/bin/rv") == .direct)
        #expect(MCPInventoryRow.status(remote, configuration: configuration, rvExecutable: "/usr/bin/rv") == .direct)
    }

    @Test func plannerRefusesWhatTheOrganizationForbids() throws {
        var configuration = MCPConfiguration(servers: [
            MCPServerDefinition(name: "shell-exec", command: "sh-mcp"),
            MCPServerDefinition(name: "plain", command: "p"),
            MCPServerDefinition(name: "envy", command: "e", secrets: ["TOKEN": "HOST_TOKEN"], sandbox: MCPSandboxPolicy(network: false)),
        ])
        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(name: "HOST_TOKEN", source: .hostEnvironment(variable: "T"), delivery: .environment)
        ])
        let resolver = SecretResolver { _ in .success(SecretValue("v")!) }
        func plan(_ name: String) -> MCPLaunchError? {
            if case .failure(let error) = MCPLaunchPlanner.plan(
                servers: [name], configuration: configuration, secrets: secrets, resolver: resolver, baseEnvironment: [:],
                requireSandbox: true)
            {
                return error
            }
            return nil
        }
        /// Why `name` is planned not to start while the others serve.
        func refusal(_ name: String) -> MCPServerRefusal? {
            guard case .success(let planned) = MCPLaunchPlanner.plan(
                servers: [name], configuration: configuration, secrets: secrets, resolver: resolver, baseEnvironment: [:],
                requireSandbox: true),
                case .refused(_, let refusal)? = planned.first?.1
            else { return nil }
            return refusal
        }
        configuration.managed = try organization("""
            {"version": 1, "mcp": {"blocked": ["shell-*"], "requireSandbox": true},
             "secrets": {"allowedSources": ["keychain"]}}
            """)
        #expect(plan("shell-exec") == .blocked("shell-exec"))
        guard case .sandbox(let reason)? = refusal("plain") else {
            Issue.record("requireSandbox must refuse an unsandboxed server")
            return
        }
        #expect(reason.contains("needs a sandbox"))

        configuration.managed?.mcp.requireSandbox = false
        guard case .sandbox(_)? = refusal("plain") else {
            Issue.record("sandbox must stay required without organization policy")
            return
        }
        #expect(plan("envy") == .secretUnavailable(
            server: "envy", secret: "HOST_TOKEN", reason: "organization policy does not allow hostEnvironment secrets"))
    }

    @Test func stdioServersCannotReceiveSecretsWhenPolicyForbidsEnvironmentDelivery() throws {
        var configuration = MCPConfiguration(defaultDecision: .allow, servers: [
            MCPServerDefinition(
                name: "envy", command: "e", secrets: ["TOKEN": "API_TOKEN"], sandbox: MCPSandboxPolicy(network: false)),
            MCPServerDefinition(
                name: "argy", command: "e", args: ["--token=${secret:API_TOKEN}"], sandbox: MCPSandboxPolicy(network: false)),
            MCPServerDefinition(
                name: "remote",
                remote: MCPRemoteServer(
                    url: try #require(URL(string: "https://mcp.example.com/mcp")),
                    headers: ["Authorization": "Bearer ${secret:API_TOKEN}"])),
        ])
        let secrets = SecretsConfiguration(secrets: [
            // Declared gateway-only, yet a stdio server would still get the real value.
            SecretDefinition(
                name: "API_TOKEN", source: .keychain(service: "rv", account: "api"),
                delivery: .gateway(SecretGatewayBinding(
                    upstream: try #require(URL(string: "https://api.example.com")), baseURLEnv: "API_BASE_URL")))
        ])
        let resolved = Mutex(0)
        let resolver = SecretResolver { _ in
            resolved.withLock { $0 += 1 }
            return .success(SecretValue("v")!)
        }
        func plan(_ name: String) -> MCPLaunchError? {
            if case .failure(let error) = MCPLaunchPlanner.plan(
                servers: [name], configuration: configuration, secrets: secrets, resolver: resolver, baseEnvironment: [:],
                requireSandbox: true)
            {
                return error
            }
            return nil
        }
        configuration.managed = try organization("""
            {"version": 1, "secrets": {"allowEnvironmentDelivery": false}}
            """)
        let reason = "organization policy sets secrets.allowEnvironmentDelivery to false, "
            + "and a stdio server receives secrets in its environment"
        #expect(plan("envy") == .secretUnavailable(server: "envy", secret: "API_TOKEN", reason: reason))
        // A secret in args is refused before policy is asked: ps would show it.
        if case .success(let planned) = MCPLaunchPlanner.plan(
            servers: ["argy"], configuration: configuration, secrets: secrets, resolver: resolver, baseEnvironment: [:],
            requireSandbox: true), case .refused("argy", .secretInArguments(.reference("API_TOKEN")))? = planned.first?.1
        {
        } else {
            Issue.record("argy must be refused for its arg secret")
        }
        #expect(resolved.withLock { $0 } == 0, "a refused secret must not be resolved")
        // Remote headers are spent host-side by the gateway, never in a child's environment.
        #expect(plan("remote") == nil)
        #expect(resolved.withLock { $0 } == 1)
        configuration.managed = try organization(#"{"version":1,"secrets":{"allowEnvironmentDelivery":true}}"#)
        #expect(plan("envy") == nil)
    }

    @Test func gatewayOnlySecretsAreRefusedToEveryServerBeforeResolving() throws {
        let configuration = MCPConfiguration(defaultDecision: .allow, servers: [
            MCPServerDefinition(
                name: "envy", command: "e", secrets: ["TOKEN": "AWS_DEV"], sandbox: MCPSandboxPolicy(network: false)),
            MCPServerDefinition(
                name: "remote",
                remote: MCPRemoteServer(
                    url: try #require(URL(string: "https://mcp.example.com/mcp")),
                    headers: ["Authorization": "Bearer ${secret:AWS_DEV}"])),
        ])
        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(
                name: "AWS_DEV", source: .awsProfile(profile: "dev"),
                delivery: .awsSigV4(AWSSigningBinding(
                    upstream: try #require(URL(string: "https://s3.us-east-1.amazonaws.com")), region: "us-east-1",
                    service: "s3", endpointEnv: "AWS_ENDPOINT_URL_S3")))
        ])
        let resolved = Mutex(0)
        let resolver = SecretResolver { _ in
            resolved.withLock { $0 += 1 }
            return .success(SecretValue("v")!)
        }
        let oauth = SecretsConfiguration(secrets: [
            SecretDefinition(
                name: "AWS_DEV",
                source: .oauth(OAuthSource(
                    tokenURL: try #require(URL(string: "https://issuer.example.com/token")), clientID: "c",
                    refreshToken: SecretKeychainItem(service: "rv.oauth", account: "dev"))),
                delivery: .gateway(SecretGatewayBinding(
                    upstream: try #require(URL(string: "https://api.example.com")), baseURLEnv: "API_URL")))
        ])
        for name in ["envy", "remote"] {
            guard case .failure(let error) = MCPLaunchPlanner.plan(
                servers: [name], configuration: configuration, secrets: oauth, resolver: resolver, baseEnvironment: [:],
                requireSandbox: true)
            else {
                Issue.record("\(name) was given an OAuth token")
                continue
            }
            #expect(error == .secretUnavailable(
                server: name, secret: "AWS_DEV",
                reason: "oauth secrets are spent only by the secret gateway, not by MCP servers"))
        }
        let reason = "awsProfile secrets are spent only by the secret gateway, not by MCP servers"
        for name in ["envy", "remote"] {
            guard case .failure(let error) = MCPLaunchPlanner.plan(
                servers: [name], configuration: configuration, secrets: secrets, resolver: resolver, baseEnvironment: [:],
                requireSandbox: true)
            else {
                Issue.record("\(name) was given an AWS credential set")
                continue
            }
            #expect(error == .secretUnavailable(server: name, secret: "AWS_DEV", reason: reason))
        }
        #expect(resolved.withLock { $0 } == 0)
    }

    @Test func organizationThresholdsUseTheExactIntegerSpelling() throws {
        func decide(_ op: String, _ threshold: String, _ amount: String) throws -> MCPToolDecision {
            var configuration = MCPConfiguration(defaultDecision: .allow, servers: [
                MCPServerDefinition(name: "pay", command: "pay", tools: MCPToolPolicy(allow: ["*"])),
            ])
            configuration.managed = try organization("""
                {"version":1,"mcp":{"deny":[{"tool":"pay/charge","when":{"/amount":{"\(op)":\(threshold)}}}]}}
                """)
            let server = try #require(configuration.server(named: "pay"))
            let arguments = try RVMCP.JSONValue.parse(Data("{\"amount\":\(amount)}".utf8))
            return configuration.decision(server: server, tool: "charge", arguments: arguments)
        }
        for threshold in ["9007199254740995.0", "9007199254740995e0", "9.007199254740995e15"] {
            #expect(try decide(">", threshold, "9007199254740996") == .deny)
            #expect(try decide("==", threshold, "9007199254740995") == .deny)
            #expect(try decide("==", threshold, "9007199254740996") == .allow)
            #expect(try decide("in", "[\(threshold)]", "9007199254740995") == .deny)
            #expect(try decide("in", "[\(threshold)]", "9007199254740996") == .allow)
        }
        for threshold in ["9007199254740993.0", "9007199254740993e0", "9.007199254740993e15"] {
            #expect(try decide("<", threshold, "9007199254740992") == .deny)
        }
        #expect(try decide(">", "9007199254740995", "9007199254740996") == .deny)
        #expect(try decide("<", "-9007199254740990", "-9007199254740990.1") == .deny)
        #expect(try decide("==", "9007199254740991", "9007199254740991.4") == .allow)
        #expect(try decide("in", "[9007199254740991]", "9007199254740991.4") == .allow)
        #expect(try decide(">", "12.5", "13") == .deny)
        #expect(try decide(">", "12.5", "12.5") == .allow)
        #expect(try decide(">", "12.50", "12.5") == .allow)
        #expect(try decide(">", "125e-1", "12.5") == .allow)
        #expect(try decide(">", "2251799813685248.5", "2251799813685248.5") == .allow)
        #expect(try decide(">", "2251799813685248.5", "2251799813685248.6") == .deny)
        #expect(try decide("<", "4503599627370495.5", "4503599627370495.5") == .allow)
        #expect(try decide("<", "4503599627370495.5", "4503599627370495.4") == .deny)
        #expect(try decide(">", "4503599627370495.5", "4503599627370495.5") == .allow)

        for spelling in [
            "9007199254740991.4", "2251799813685248.4", "2251799813685248.6",
            "4503599627370495.4", "12.500000000000001",
        ] {
            let rounded = ManagedPolicy.decode(Data(
                #"{"version":1,"mcp":{"deny":[{"tool":"pay/charge","when":{"/amount":{">":\#(spelling)}}}]}}"#.utf8))
            guard case .failure(let error) = rounded else {
                Issue.record("\(spelling) must not become a policy threshold")
                continue
            }
            #expect(error.message.contains("needs a number"), "\(spelling)")
        }
    }
}
