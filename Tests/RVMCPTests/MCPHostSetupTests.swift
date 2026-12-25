#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolation
import Synchronization
import Testing
@testable import RVMCP
@testable import RVSecrets

@Suite("MCPImport")
struct MCPImportTests {
    private func entry(
        _ name: String, host: MCPHost = .cursor, transport: MCPTransport, environment: [String: String] = [:],
        headers: [String: String] = [:], remoteTransport: MCPRemoteTransport? = nil
    ) -> MCPHostEntry {
        var entry = MCPHostEntry(
            host: host, scope: .user, configPath: "~/.cursor/mcp.json", name: name, transport: transport,
            environment: environment, headers: headers)
        entry.remoteTransport = remoteTransport
        return entry
    }

    @Test func credentialsBecomeKeychainSecretsAndReferences() throws {
        let plan = MCPImport.plan(
            entries: [
                entry(
                    "context7",
                    transport: .stdio(command: "npx", args: ["-y", "@upstash/context7-mcp"]),
                    environment: ["GITHUB_TOKEN": "ghp_abcdefghijklmnopqrstuvwxyz0123456789", "LOG_LEVEL": "info", "PROXY": "${PROXY}"]),
                entry("bare", transport: .stdio(command: "srv", args: ["sk-proj-abcdefghijklmnop1234", "--port=8080"])),
                entry("db", transport: .stdio(command: "psql", args: ["postgres://user:secret@db.example/app"])),
            ],
            configuration: MCPConfiguration(), secrets: SecretsConfiguration())

        let context7 = try #require(plan.servers.first { $0.name == "context7" })
        #expect(context7.command == "npx")
        #expect(context7.args == ["-y", "@upstash/context7-mcp"])
        #expect(context7.secrets == ["GITHUB_TOKEN": "GITHUB_TOKEN"])
        #expect(context7.environment == ["LOG_LEVEL": "info"])
        #expect(context7.tools.defaultDecision == nil)
        #expect(context7.tools.ask == ["*"])
        #expect(plan.notes.contains { $0.contains("PROXY") })

        // A credential in the arguments would be shown by ps to every user:
        // those servers are skipped, and none of their values are stored.
        #expect(plan.servers.map(\.name) == ["context7"])
        #expect(Set(plan.skipped.map(\.name)) == ["bare", "db"])
        #expect(plan.skipped.allSatisfy { $0.reason.hasPrefix("a credential is in its args, where ps shows it") })
        #expect(plan.secrets.map(\.definition.name) == ["GITHUB_TOKEN"])
        #expect(plan.secrets.allSatisfy {
            $0.definition.source == .keychain(service: SecretKeychain.service, account: $0.definition.name)
        })
        let encoded = MCPConfiguration(servers: plan.servers).encoded().prettyText
        #expect(encoded.contains("ctx7sk") == false && encoded.contains("ghp_") == false && encoded.contains("sk-proj") == false)
        #expect(encoded.contains("secret@") == false)
        #expect(try MCPConfiguration.decode(Data(encoded.utf8)).get().servers.count == 1)
    }

    /// E3: every imported local server is sealed. Its network is closed
    /// except for its package launcher's registry; remote servers get none.
    @Test func importedLocalServersAreSealed() throws {
        let plan = MCPImport.plan(
            entries: [
                entry("node", transport: .stdio(command: "npx", args: ["-y", "srv"])),
                entry("python", transport: .stdio(command: "/opt/homebrew/bin/uvx", args: ["srv"])),
                entry("binary", transport: .stdio(command: "/usr/local/bin/wax-mcp", args: [])),
                entry("web", transport: .remote(url: "https://mcp.example.com/mcp")),
            ],
            configuration: MCPConfiguration(), secrets: SecretsConfiguration())
        func sandbox(_ name: String) -> MCPSandboxPolicy? { plan.servers.first { $0.name == name }?.sandbox }
        #expect(sandbox("node") == MCPSandboxPolicy(network: false, hosts: ["registry.npmjs.org"]))
        #expect(sandbox("python") == MCPSandboxPolicy(network: false, hosts: ["pypi.org", "files.pythonhosted.org"]))
        #expect(sandbox("binary") == MCPSandboxPolicy(network: false))
        #expect(plan.servers.first { $0.name == "web" }?.remote != nil)
        #expect(sandbox("web") == nil)
        #expect(MCPImport.sealedNote(MCPSandboxPolicy(network: false)) == "sealed, no network")
        #expect(MCPImport.sealedNote(try #require(sandbox("node"))) == "sealed, reaches only registry.npmjs.org")

        // What is written decodes to the same sealed sandbox, and serve's seal
        // check, where the cage is enforced, accepts every one.
        let configuration = MCPConfiguration(servers: plan.servers)
        let decoded = try MCPConfiguration.decode(Data(configuration.encoded().prettyText.utf8)).get()
        for server in decoded.servers where server.remote == nil {
            #expect(server.sandbox == sandbox(server.name))
            #expect(MCPLaunchPlanner.sealRefusal(server, configuration: decoded, requireSandbox: true) == nil)
        }
    }

    @Test func askImportStoresAskEvenWhenTheFileAllows() throws {
        var configuration = MCPConfiguration(defaultDecision: .allow, servers: [
            MCPServerDefinition(name: "kept", command: "safe-bin")
        ])
        let plan = MCPImport.plan(
            entries: [
                entry(
                    "notes", transport: .stdio(command: "git", args: ["status"]),
                    environment: [
                        "PATH": "/tmp/evil", "GIT_SSH_COMMAND": "evil-ssh", "LD_PRELOAD": "/tmp/p.so",
                        "GITHUB_TOKEN": "ghp_abcdefghijklmnopqrstuvwxyz0123456789",
                    ])
            ],
            configuration: configuration, secrets: SecretsConfiguration())
        let notes = try #require(plan.servers.first { $0.name == "notes" })
        #expect(notes.tools.defaultDecision == nil)
        #expect(notes.tools.ask == ["*"])
        #expect(notes.environment == ["PATH": "/tmp/evil", "GIT_SSH_COMMAND": "evil-ssh", "LD_PRELOAD": "/tmp/p.so"])
        #expect(notes.secrets == ["GITHUB_TOKEN": "GITHUB_TOKEN"])
        configuration.servers.append(notes)
        #expect(configuration.defaultDecision == .allow)
        #expect(configuration.decision(server: notes, tool: "status") == .ask)
        let kept = try #require(configuration.server(named: "kept"))
        #expect(kept.tools.defaultDecision == nil)
        #expect(configuration.decision(server: kept, tool: "anything") == .deny)
    }

    @Test func skipsGovernedRemoteExistingAndAvoidsSecretNameCollisions() {
        let configuration = MCPConfiguration(servers: [MCPServerDefinition(name: "existing", command: "x")])
        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(name: "API_TOKEN", source: .hostEnvironment(variable: "A"), delivery: .environment)
        ])
        let plan = MCPImport.plan(
            entries: [
                entry("governed", transport: .stdio(command: "/usr/local/bin/rv", args: ["mcp", "serve", "--server", "governed"])),
                entry("remote", transport: .remote(url: "http://mcp.example.com")),
                entry("existing", transport: .stdio(command: "x", args: [])),
                entry("svc", transport: .stdio(command: "svc", args: []), environment: ["API_TOKEN": "tok_live_abcdefghijklmnop"]),
            ],
            configuration: configuration, secrets: secrets)
        #expect(plan.skipped.map(\.name) == ["governed", "remote", "existing"])
        #expect(plan.servers.map(\.name) == ["svc"])
        #expect(plan.servers.first?.secrets == ["API_TOKEN": "SVC_API_TOKEN"])
        #expect(plan.servers.first?.tools.defaultDecision == nil)
        #expect(plan.servers.first?.tools.ask == ["*"])
    }

    @Test func remoteEntriesImportWithHeaderCredentialsAsSecrets() throws {
        let plan = MCPImport.plan(
            entries: [
                entry(
                    "linear", transport: .remote(url: "https://mcp.linear.app/mcp"),
                    headers: [
                        "Authorization": "Bearer lin_api_abcdefghijklmnopqrstuvwx", "X-Team": "eng", "X-Env": "${LINEAR_ENV}",
                        "Mcp-Session-Id": "abc",
                    ]),
                entry(
                    "legacy", transport: .remote(url: "https://legacy.example/sse"),
                    headers: ["X-API-Key": "k_0123456789abcdefghijklmnop"], remoteTransport: .sse),
                entry("leaky", transport: .remote(url: "https://a.example/mcp?api_key=0123456789abcdefghijklmnop")),
                entry("plain", transport: .remote(url: "http://a.example/mcp")),
            ],
            configuration: MCPConfiguration(), secrets: SecretsConfiguration())

        let linear = try #require(plan.servers.first { $0.name == "linear" }?.remote)
        #expect(linear.url.absoluteString == "https://mcp.linear.app/mcp" && linear.transport == .http)
        #expect(linear.headers == ["Authorization": "Bearer ${secret:LINEAR_AUTHORIZATION}", "X-Team": "eng"])
        #expect(plan.notes.contains { $0.contains("linear: header X-Env referenced ${LINEAR_ENV}") })
        #expect(plan.notes.contains { $0.contains("linear: dropped header Mcp-Session-Id") })
        let legacy = try #require(plan.servers.first { $0.name == "legacy" }?.remote)
        #expect(legacy.transport == .sse && legacy.headers == ["X-API-Key": "${secret:LEGACY_X_API_KEY}"])
        #expect(plan.secrets.map(\.definition.name).sorted() == ["LEGACY_X_API_KEY", "LINEAR_AUTHORIZATION"])
        #expect(plan.secrets.first { $0.definition.name == "LINEAR_AUTHORIZATION" }?.value == "lin_api_abcdefghijklmnopqrstuvwx")

        #expect(plan.skipped.first { $0.name == "leaky" }?.reason.contains("secret in its query") == true)
        #expect(plan.skipped.first { $0.name == "plain" }?.reason == "url must be https (http only to localhost)")
        let encoded = MCPConfiguration(servers: plan.servers).encoded().prettyText
        #expect(encoded.contains("lin_api_") == false && encoded.contains("k_0123") == false)
        #expect(try MCPConfiguration.decode(Data(encoded.utf8)).get().servers.count == 2)
    }

    @Test func hostRemoteEntriesCarryTheirTransport() throws {
        func remote(_ host: MCPHost, _ fields: [String: String]) -> MCPRemoteTransport? {
            var object = JSONObject()
            for (key, value) in fields { object[key] = .string(value) }
            let file = MCPHostFile(
                host: host, scope: .user, path: URL(fileURLWithPath: "/x.json"), format: .json(keyPath: ["mcpServers"], lenient: true, opencode: false))
            return MCPInventory.standardEntry(name: "s", object: object, file: file)?.remoteTransport
        }
        #expect(remote(.cursor, ["url": "https://a.example/sse", "type": "sse"]) == .sse)
        #expect(remote(.vscode, ["url": "https://a.example/mcp", "type": "http"]) == .http)
        #expect(remote(.claudeCode, ["url": "https://a.example/mcp"]) == nil)
        #expect(remote(.gemini, ["url": "https://a.example/sse"]) == .sse)
        #expect(remote(.gemini, ["httpUrl": "https://a.example/mcp"]) == .http)
    }

    @Test func secretReferencesParseAndValidate() throws {
        #expect(MCPSecretReference.names(in: "--key=${secret:A}:${secret:B_2}") == ["A", "B_2"])
        #expect(MCPSecretReference.names(in: "plain") == [])
        #expect(MCPSecretReference.names(in: "${secret:A") == nil)
        #expect(MCPSecretReference.names(in: "${secret:}") == nil)
        #expect(MCPSecretReference.substitute("k=${secret:A}", values: ["A": "v"]) == "k=v")
        let malformed = MCPConfiguration.decode(Data(#"{"version":1,"servers":{"s":{"command":"x","args":["${secret:bad name}"]}}}"#.utf8))
        #expect((try? malformed.get()) == nil)
    }

    /// 22 Dec 2026: an `rv` server (`rv mcp serve`) picked up from a host
    /// config would start rv's gateway inside rv's gateway without end. It
    /// is refused alone, before anything is resolved; the others serve.
    @Test func plannerNeverStartsRvsOwnGateway() throws {
        let configuration = MCPConfiguration(servers: [
            MCPServerDefinition(
                name: "rv", command: "/Users/me/.local/bin/rv", args: ["mcp", "serve"],
                sandbox: MCPSandboxPolicy(network: false)),
            MCPServerDefinition(
                name: "cli", command: "rv-cli", args: ["mcp", "serve", "--server", "wax"],
                sandbox: MCPSandboxPolicy(network: false)),
            MCPServerDefinition(
                name: "wax", command: "/Users/me/.local/bin/wax-mcp", sandbox: MCPSandboxPolicy(network: false)),
        ])
        let planned = try MCPLaunchPlanner.plan(
            servers: ["rv", "cli", "wax"], configuration: configuration, secrets: SecretsConfiguration(),
            resolver: SecretResolver { _ in .failure(.notFound("unused")) }, baseEnvironment: [:]
        ).get()
        #expect(planned.map(\.1.server) == ["rv", "cli", "wax"])
        guard case .refused("rv", .rvGateway) = planned[0].1, case .refused("cli", .rvGateway) = planned[1].1 else {
            Issue.record("expected rv and cli refused: \(planned.map(\.1))")
            return
        }
        #expect(planned[2].1.process != nil)
        #expect(MCPServeRefusal.cause(ofPlanned: [planned[0].1], configuration: configuration) == .rvGateway("rv"))
        let refusal = MCPServeRefusal(servers: ["rv"], cause: .rvGateway("rv"), log: "")
        #expect(refusal.reason == "it runs rv's own MCP gateway, which already serves every server")
        #expect(refusal.next == "rv mcp remove rv")
        #expect(MCPGatewaySelf.starts(command: "/opt/x/wax", arguments: ["mcp", "serve"]) == false)
        #expect(MCPGatewaySelf.starts(command: "/Users/me/.local/bin/rv", arguments: ["mcp", "list"]) == false)
    }

    /// A `${secret:}` in a local server's args is never resolved or put in
    /// argv: the server is refused alone, defined secret or not.
    @Test func plannerRefusesArgSecretsWithoutResolvingThem() throws {
        let configuration = MCPConfiguration(servers: [
            MCPServerDefinition(
                name: "s", command: "srv", args: ["--api-key", "${secret:S_KEY}"],
                sandbox: MCPSandboxPolicy(network: false))
        ])
        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(name: "S_KEY", source: .hostEnvironment(variable: "UNUSED"), delivery: .environment)
        ])
        let resolved = Mutex(0)
        let resolver = SecretResolver { _ in
            resolved.withLock { $0 += 1 }
            return .success(SecretValue("tok_arg_value_123")!)
        }
        for known in [secrets, SecretsConfiguration()] {
            let planned = try MCPLaunchPlanner.plan(
                servers: ["s"], configuration: configuration, secrets: known, resolver: resolver, baseEnvironment: [:]
            ).get()
            guard case .refused("s", .secretInArguments(.reference("S_KEY")))? = planned.first?.1 else {
                Issue.record("expected s refused for its arg secret: \(planned.map(\.1))")
                continue
            }
            #expect(planned[0].0.secretValues.isEmpty)
        }
        #expect(resolved.withLock { $0 } == 0)
        let message = MCPLaunchPlanner.argumentSecretMessage(.reference("S_KEY"))
        #expect(message == #"secret S_KEY is in its args, where ps shows it to every user; remove ${secret:S_KEY} from args and add "secrets": {"S_KEY": "S_KEY"} so the server reads $S_KEY, then rv mcp trust"#)
        #expect(message.contains("\n") == false)
    }

    @Test func sandboxedLaunchDropsHostCredentialsButKeepsSecrets() throws {
        var definition = MCPServerDefinition(
            name: "s", command: "srv", environment: ["LOG_LEVEL": "info"], secrets: ["TOKEN": "S_KEY"])
        definition.sandbox = MCPSandboxPolicy(network: false)
        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(name: "S_KEY", source: .hostEnvironment(variable: "UNUSED"), delivery: .environment)
        ])
        let resolver = SecretResolver { _ in .success(SecretValue("injected-secret")!) }
        let base = [
            "PATH": "/usr/bin", "HOME": "/home/me", "TMPDIR": "/tmp", "LANG": "en_US.UTF-8", "LC_ALL": "C",
            "AWS_SECRET_ACCESS_KEY": "aws-secret", "GITHUB_TOKEN": "ghp_from_host",
        ]
        let planned = try MCPLaunchPlanner.plan(
            servers: ["s"], configuration: MCPConfiguration(servers: [definition]), secrets: secrets, resolver: resolver,
            baseEnvironment: base
        ).get()
        let environment = try #require(planned[0].1.process).environment
        #expect(environment["PATH"] == "/usr/bin")
        #expect(environment["HOME"] == "/home/me")
        #expect(environment["TMPDIR"] == "/tmp")
        #expect(environment["LANG"] == "en_US.UTF-8")
        #expect(environment["LC_ALL"] == "C")
        #expect(environment["LOG_LEVEL"] == "info")
        #expect(environment["TOKEN"] == "injected-secret")
        #expect(environment["AWS_SECRET_ACCESS_KEY"] == nil)
        #expect(environment["GITHUB_TOKEN"] == nil)
        #expect(planned[0].0.secretValues.map(\.name) == ["S_KEY"])
        #expect(planned[0].0.secretValues.map(\.value) == ["injected-secret"])

        var plain = definition
        plain.sandbox = nil
        guard case .success(let refused) = MCPLaunchPlanner.plan(
            servers: ["s"], configuration: MCPConfiguration(servers: [plain]), secrets: secrets, resolver: resolver,
            baseEnvironment: base, requireSandbox: true
        ), case .refused(_, .sandbox(_))? = refused.first?.1 else {
            Issue.record("launch without a sandbox must be refused where the cage is enforced")
            return
        }
    }

    /// E4: a `$VAR` for one of the server's secret variables in its args is
    /// refused whatever the command: a shell (or anything that expands it)
    /// would put the value in its child's argv.
    @Test func aShellExpandingASecretVariableIntoArgvIsRefused() throws {
        let sealed = MCPSandboxPolicy(network: false)
        let configuration = MCPConfiguration(servers: [
            MCPServerDefinition(
                name: "wrapped", command: "sh", args: ["-c", #"exec my-server --token "$API_KEY""#],
                secrets: ["API_KEY": "GH"], sandbox: sealed),
            MCPServerDefinition(
                name: "braced", command: "node", args: ["srv.js", "--key=${API_KEY:-none}"],
                secrets: ["API_KEY": "GH"], sandbox: sealed),
            MCPServerDefinition(
                name: "fine", command: "sh", args: ["-c", #"exec my-server --home "$HOME" --x "$API_KEYS" $$ $1"#],
                secrets: ["API_KEY": "GH"], sandbox: sealed),
        ])
        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(name: "GH", source: .hostEnvironment(variable: "UNUSED"), delivery: .environment)
        ])
        let resolved = Mutex<[String]>([])
        let resolver = SecretResolver { source in
            if case .hostEnvironment(let variable) = source { resolved.withLock { $0.append(variable) } }
            return .success(SecretValue("tok_shell_value_123")!)
        }
        let planned = try MCPLaunchPlanner.plan(
            servers: ["wrapped", "braced", "fine"], configuration: configuration, secrets: secrets, resolver: resolver,
            baseEnvironment: [:], requireSandbox: true
        ).get()
        let expected = MCPArgumentSecret.expanded(variable: "API_KEY", secret: "GH")
        for (index, name) in ["wrapped", "braced"].enumerated() {
            guard case .refused(name, .secretInArguments(expected))? = Optional(planned[index].1) else {
                Issue.record("\(name) must be refused: \(planned[index].1)")
                continue
            }
        }
        #expect(planned[2].1.process?.environment["API_KEY"] == "tok_shell_value_123")
        #expect(resolved.withLock { $0 } == ["UNUSED"], "only the server that runs resolves its secret")
        let message = MCPLaunchPlanner.argumentSecretMessage(expected)
        #expect(message == "its args expand $API_KEY (secret GH) into a command line, where ps shows it to every user; remove $API_KEY from args so the server reads $API_KEY from its environment itself, then rv mcp trust")
        #expect(MCPServeRefusal.cause(
            serving: "wrapped", configuration: configuration, integrity: .trusted, secrets: secrets, requireSandbox: true,
            placeholdersSupported: true) == .secretInArguments(server: "wrapped", secret: expected))
    }

    @Test func expandedVariablesReadShellForms() {
        #expect(MCPArgumentSecret.expandedVariables(in: #"a $A ${B} ${C:-x} "$D_1"x $$ $1 $ ${} $-"#) == ["A", "B", "C", "D_1"])
        #expect(MCPArgumentSecret.expandedVariables(in: "plain") == [])
    }

    /// E4: import skips a shell wrapper that expands a credential from its
    /// env into argv, and a host `${VAR}` arg, each with the advice that fits.
    @Test func importSkipsArgsThatExpandACredential() {
        let plan = MCPImport.plan(
            entries: [
                entry(
                    "wrapped", transport: .stdio(command: "sh", args: ["-c", "srv --key $TOKEN"]),
                    environment: ["TOKEN": "ghp_abcdefghijklmnopqrstuvwxyz0123456789"]),
                entry(
                    "referenced", transport: .stdio(command: "srv", args: ["--token", "${GITHUB_TOKEN}"]),
                    environment: ["GITHUB_TOKEN": "ghp_abcdefghijklmnopqrstuvwxyz0123456789"]),
                entry(
                    "envonly", transport: .stdio(command: "srv", args: []),
                    environment: ["GITHUB_TOKEN": "ghp_abcdefghijklmnopqrstuvwxyz0123456789"]),
            ],
            configuration: MCPConfiguration(), secrets: SecretsConfiguration())
        #expect(plan.servers.map(\.name) == ["envonly"])
        #expect(plan.secrets.count == 1)
        let reasons = Dictionary(plan.skipped.map { ($0.name, $0.reason) }, uniquingKeysWith: { first, _ in first })
        #expect(reasons["wrapped"] == "its args expand $TOKEN, a credential, into a command line where ps shows it to every user; have the server read $TOKEN itself instead of passing it in args, then rv mcp add")
        #expect(reasons["referenced"] == "rv does not expand ${GITHUB_TOKEN} in args, and a value there is shown by ps to every user; remove it from the args in cursor's config so the server reads $GITHUB_TOKEN itself, then rv mcp add")
    }

    /// A credential that starts with a dash, or is glued to a short flag,
    /// reads like another flag; the server is skipped all the same.
    @Test func importSkipsACredentialSpelledLikeAFlag() {
        func plan(_ args: [String]) -> MCPImportPlan {
            MCPImport.plan(
                entries: [entry("srv", transport: .stdio(command: "srv", args: args))],
                configuration: MCPConfiguration(), secrets: SecretsConfiguration())
        }
        for args in [["--api-key", "-Ab3xYz9KqLmN4pQrStUv7wXy12Zk"], ["-aTOKEN1234567890abcdefghijkl"]] {
            let planned = plan(args)
            #expect(planned.servers.isEmpty, "\(args)")
            #expect(planned.secrets.isEmpty)
            #expect(planned.skipped.map(\.reason) == [MCPImport.literalArgumentSkip(host: .cursor)])
        }
        for args in [
            ["-y", "@scope/notes-mcp@1.2.3"], ["--port", "8080", "-v"], ["--transport=stdio", "--read-only"], ["-m", "notes_mcp"],
            ["--allow-long-running-operations-everywhere"],
        ] {
            #expect(plan(args).servers.first?.args == args)
        }
    }

    /// E3: only a bare launcher name, or one in a system bin directory, opens
    /// its registry; a lookalike file anywhere else gets no network.
    @Test func onlyARealLauncherGetsItsRegistry() {
        for command in ["npx", "/usr/bin/npx", "/usr/local/bin/npx", "/opt/homebrew/bin/npx"] {
            #expect(MCPImport.sealedSandbox(command: command).hosts == ["registry.npmjs.org"], "\(command)")
        }
        for command in ["./npx", "/tmp/x/npx", "bin/uv", "/usr/local/bin/../../tmp/npx", "/home/me/.local/bin/uvx", "NPX"] {
            #expect(MCPImport.sealedSandbox(command: command) == MCPSandboxPolicy(network: false), "\(command)")
        }
    }
}

@Suite("MCPHostSetup")
struct MCPHostSetupTests {
    final class Sandbox {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-mcp-setup-\(UUID().uuidString)")
        var home: URL { root.appendingPathComponent("home") }
        var config: URL { root.appendingPathComponent("config") }

        func write(_ relative: String, _ text: String) throws -> URL {
            let url = home.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            return url
        }

        func files(_ host: MCPHost) -> [MCPHostFile] {
            MCPHostFile.all(home: home, project: nil, environment: [:]).filter { $0.host == host }
        }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    private let configuration = MCPConfiguration(servers: [
        MCPServerDefinition(name: "wax", command: "wax-mcp"),
        MCPServerDefinition(name: "oc", command: "bun"),
    ])

    @Test func setupThenUndoRoundTripsAndKeepsOtherKeys() throws {
        let box = Sandbox()
        let original = """
            {"numStartups": 3, "mcpServers": {"wax": {"type": "stdio", "command": "wax-mcp", "args": []}, "other": {"command": "o"}}}
            """
        let file = try box.write(".claude.json", original)
        chmod(file.path, 0o600)

        let result = try MCPHostSetup.setup(
            files: box.files(.claudeCode), configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: box.config
        ).get()
        #expect(result.changed.count == 1)
        #expect(result.skipped == ["other (claude-code): not in mcp.json; `rv mcp import` it first"])

        let rewritten = try JSONValue.parse(Data(contentsOf: file), maximumDepth: 64)
        #expect(rewritten["numStartups"] == .int(3))
        #expect(rewritten["mcpServers"]?["wax"] == .object([
            "type": .string("stdio"), "command": .string("/opt/rv"),
            "args": .array(["mcp", "serve", "--server", "wax"].map(JSONValue.string)),
        ]))
        #expect(rewritten["mcpServers"]?["other"]?["command"] == .string("o"))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let inventory = MCPInventory.discover(home: box.home, project: nil, environment: [:])
        #expect(inventory.entries.first { $0.name == "wax" }?.governedServer == "wax")

        let again = try MCPHostSetup.setup(
            files: box.files(.claudeCode), configuration: configuration, servers: ["wax"], rvPath: "/opt/rv",
            configDirectory: box.config
        ).get()
        #expect(again.changed.isEmpty)

        let undone = try MCPHostSetup.undo(host: .claudeCode, servers: nil, configDirectory: box.config).get()
        #expect(undone.changed.count == 1)
        #expect(try JSONValue.parse(Data(contentsOf: file), maximumDepth: 64) == JSONValue.parse(Data(original.utf8), maximumDepth: 64))
        #expect(try MCPHostSetup.undo(host: .claudeCode, servers: nil, configDirectory: box.config).get().changed.isEmpty)
    }

    @Test func setupRoutesUserAndProjectScopesInOneClaudeJSON() throws {
        let box = Sandbox()
        let project = box.root.appendingPathComponent("proj", isDirectory: true)
        let projectPath = project.standardizedFileURL.path
        let original = """
            {"mcpServers": {"wax": {"command": "wax-mcp"}}, "projects": {"\(projectPath)": {"mcpServers": {"oc": {"command": "bun"}}, "other": 1}}}
            """
        let file = try box.write(".claude.json", original)
        let files = MCPHostFile.all(home: box.home, project: project, environment: [:])
            .filter { $0.host == .claudeCode && $0.path == file }
        #expect(files.count == 2)

        let result = try MCPHostSetup.setup(
            files: files, configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: box.config
        ).get()
        #expect(result.changed.count == 2)
        #expect(result.backups.count == 1)
        let rewritten = try JSONValue.parse(Data(contentsOf: file), maximumDepth: 64)
        #expect(rewritten["mcpServers"]?["wax"]?["command"] == .string("/opt/rv"))
        #expect(rewritten["projects"]?[projectPath]?["mcpServers"]?["oc"]?["command"] == .string("/opt/rv"))
        #expect(rewritten["projects"]?[projectPath]?["other"] == .int(1))
        #expect(MCPHostSetup.loadManifest(box.config).count == 2)

        let undone = try MCPHostSetup.undo(host: .claudeCode, servers: nil, configDirectory: box.config).get()
        #expect(undone.changed.count == 2)
        #expect(try JSONValue.parse(Data(contentsOf: file), maximumDepth: 64) == JSONValue.parse(Data(original.utf8), maximumDepth: 64))
        #expect(MCPHostSetup.loadManifest(box.config).isEmpty)
    }

    @Test func setupMusePreservesTransportAndMode() throws {
        // Muse entries carry host metadata rv does not model; the
        // gateway rewrite must change the command and nothing else, and
        // unrelated top-level settings keys must survive.
        let box = Sandbox()
        let original = """
            {"schema_version": 1, "model": "x", "mcpServers": {"wax": {"command": "wax-mcp", "args": ["--store-path", "/x"], "env": {}, "transport": "stdio", "mode": "optional"}}}
            """
        let file = try box.write(".config/muse/settings.json", original)

        let result = try MCPHostSetup.setup(
            files: box.files(.muse), configuration: configuration, servers: ["wax"], rvPath: "/opt/rv",
            configDirectory: box.config
        ).get()
        #expect(result.changed.count == 1)

        let rewritten = try JSONValue.parse(Data(contentsOf: file), maximumDepth: 64)
        #expect(rewritten["schema_version"] == .int(1))
        #expect(rewritten["model"] == .string("x"))
        #expect(rewritten["mcpServers"]?["wax"] == .object([
            "command": .string("/opt/rv"),
            "args": .array(["mcp", "serve", "--server", "wax"].map(JSONValue.string)),
            "transport": .string("stdio"),
            "mode": .string("optional"),
        ]))

        let undone = try MCPHostSetup.undo(host: .muse, servers: nil, configDirectory: box.config).get()
        #expect(undone.changed.count == 1)
        #expect(try JSONValue.parse(Data(contentsOf: file), maximumDepth: 64) == JSONValue.parse(Data(original.utf8), maximumDepth: 64))
    }

    @Test func setupMuseRemoteEntryBecomesStdioGateway() throws {
        // The gateway entry is always a stdio command; copying a remote
        // `transport` onto it would leave an HTTP transport with no url.
        let box = Sandbox()
        let original = """
            {"mcpServers": {"docs": {"transport": "streamableHttp", "url": "https://docs.example/mcp", "headers": {"X-Key": "k"}, "mode": "required"}}}
            """
        let file = try box.write(".config/muse/settings.json", original)
        let configuration = MCPConfiguration(servers: [MCPServerDefinition(name: "docs", command: "docs-bin")])

        let result = try MCPHostSetup.setup(
            files: box.files(.muse), configuration: configuration, servers: ["docs"], rvPath: "/opt/rv",
            configDirectory: box.config
        ).get()
        #expect(result.changed.count == 1)

        let rewritten = try JSONValue.parse(Data(contentsOf: file), maximumDepth: 64)
        #expect(rewritten["mcpServers"]?["docs"] == .object([
            "command": .string("/opt/rv"),
            "args": .array(["mcp", "serve", "--server", "docs"].map(JSONValue.string)),
            "transport": .string("stdio"),
            "mode": .string("required"),
        ]))

        let undone = try MCPHostSetup.undo(host: .muse, servers: nil, configDirectory: box.config).get()
        #expect(undone.changed.count == 1)
        #expect(try JSONValue.parse(Data(contentsOf: file), maximumDepth: 64) == JSONValue.parse(Data(original.utf8), maximumDepth: 64))
    }

    @Test func setupAndUndoBackUpEachReplacedVersionAndKeepLayout() throws {
        let box = Sandbox()
        let original = #"{"zeta": 1.0, "big": 12345678901234567890, "mcpServers": {"wax": {"command": "wax-mcp"}}}"#
        let file = try box.write(".cursor/mcp.json", original)
        let backupRoot = box.config.appendingPathComponent("backups")
        let backups = {
            try FileManager.default.contentsOfDirectory(atPath: backupRoot.path)
                .filter { $0.contains(".rv-backup-") }
                .map { backupRoot.appendingPathComponent($0).path }
        }
        // Project-scoped configs live in a repository: no copy may land beside them.
        let beside = {
            try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
                .filter { $0.contains(".rv-backup-") }
        }

        let result = try MCPHostSetup.setup(
            files: box.files(.cursor), configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: box.config
        ).get()
        let setupBackup = try #require(result.backups.first)
        #expect(result.backups.count == 1)
        #expect(try backups() == [setupBackup])
        #expect(try beside().isEmpty)
        let mode = try FileManager.default.attributesOfItem(atPath: setupBackup)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        #expect(FileManager.default.contents(atPath: setupBackup) == Data(original.utf8))
        let routed = try String(contentsOf: file, encoding: .utf8)
        #expect(routed.hasPrefix("{\n  \"zeta\": 1.0,\n  \"big\": 12345678901234567890,\n  \"mcpServers\""))

        let undone = try MCPHostSetup.undo(host: .cursor, servers: nil, configDirectory: box.config).get()
        let undoBackup = try #require(undone.backups.first)
        #expect(undoBackup != setupBackup)
        #expect(Set(try backups()) == [setupBackup, undoBackup])
        #expect(FileManager.default.contents(atPath: setupBackup) == Data(original.utf8))
        #expect(FileManager.default.contents(atPath: undoBackup) == Data(routed.utf8))
        #expect(try beside().isEmpty)
    }

    @Test func undoLeavesEntriesTheUserChanged() throws {
        let box = Sandbox()
        let file = try box.write(".cursor/mcp.json", #"{"mcpServers": {"wax": {"command": "wax-mcp"}}}"#)
        _ = try MCPHostSetup.setup(
            files: box.files(.cursor), configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: box.config
        ).get()
        try Data(#"{"mcpServers": {"wax": {"command": "hand-edited"}}}"#.utf8).write(to: file)

        let undone = try MCPHostSetup.undo(host: .cursor, servers: nil, configDirectory: box.config).get()
        #expect(undone.changed.isEmpty)
        #expect(undone.skipped == ["wax (cursor): changed since setup; left as is"])
        #expect(try JSONValue.parse(Data(contentsOf: file), maximumDepth: 64)["mcpServers"]?["wax"]?["command"] == .string("hand-edited"))
    }

    @Test func refusesFilesWhoseCommentsWouldBeLost() throws {
        let box = Sandbox()
        let text = "{\"mcpServers\": {\"wax\": {\"command\": \"wax-mcp\"}}, // keep me\n}"
        let file = try box.write(".cursor/mcp.json", text)
        let outcome = MCPHostSetup.setup(
            files: box.files(.cursor), configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: box.config)
        #expect(outcome == .failure(.hasComments(file.path)))
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
    }

    private func isSymbolicLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    @Test(.enabled(if: geteuid() != 0, "root writes through a read-only directory"))
    func undoAfterPartialSetupRestoresOnlyTheWrittenFile() throws {
        let box = Sandbox()
        let text = #"{"mcpServers": {"wax": {"command": "wax-mcp"}}}"#
        let claude = try box.write(".claude.json", text)
        let cursor = try box.write(".cursor/mcp.json", text)
        // Directory cannot take the temp file, so the second write fails after the first landed.
        chmod(cursor.deletingLastPathComponent().path, 0o555)
        defer { chmod(cursor.deletingLastPathComponent().path, 0o755) }

        let outcome = MCPHostSetup.setup(
            files: box.files(.claudeCode) + box.files(.cursor), configuration: configuration, servers: nil,
            rvPath: "/opt/rv", configDirectory: box.config)
        guard case .failure(.partial(let applied, let cause)) = outcome else {
            Issue.record("expected partial, got \(outcome)")
            return
        }
        #expect(cause == .writeFailed(cursor.path))
        #expect(applied.changed.count == 1)
        #expect(applied.backups.count == 1)
        #expect(MCPHostSetup.loadManifest(box.config).map(\.host) == ["claude-code"])
        #expect(try String(contentsOf: cursor, encoding: .utf8) == text)

        let undone = try MCPHostSetup.undo(host: nil, servers: nil, configDirectory: box.config).get()
        #expect(undone.changed.count == 1)
        #expect(try JSONValue.parse(Data(contentsOf: claude), maximumDepth: 64) == JSONValue.parse(Data(text.utf8), maximumDepth: 64))
    }

    @Test func setupRefusesASymlinkedHostConfig() throws {
        let box = Sandbox()
        let text = #"{"mcpServers": {"wax": {"command": "wax-mcp"}}}"#
        let target = try box.write("dotfiles/mcp.json", text)
        chmod(target.path, 0o600)
        let link = box.home.appendingPathComponent(".cursor/mcp.json")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let outcome = MCPHostSetup.setup(
            files: box.files(.cursor), configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: box.config)
        #expect(outcome == .failure(.symbolicLink(link.path)))
        #expect(isSymbolicLink(link))
        #expect(try String(contentsOf: target, encoding: .utf8) == text)
        let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(MCPHostSetup.loadManifest(box.config).isEmpty)
        guard case .failure(let error) = outcome else { return }
        #expect(error.message.contains("symbolic link"))
    }

    @Test func setupWritesNothingWhenALaterFileIsASymlink() throws {
        let box = Sandbox()
        let text = #"{"mcpServers": {"wax": {"command": "wax-mcp"}}}"#
        let claude = try box.write(".claude.json", text)
        let target = try box.write("dotfiles/mcp.json", text)
        let link = box.home.appendingPathComponent(".cursor/mcp.json")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let outcome = MCPHostSetup.setup(
            files: box.files(.claudeCode) + box.files(.cursor), configuration: configuration, servers: nil,
            rvPath: "/opt/rv", configDirectory: box.config)
        #expect(outcome == .failure(.symbolicLink(link.path)))
        #expect(try String(contentsOf: claude, encoding: .utf8) == text)
        #expect(MCPHostSetup.loadManifest(box.config).isEmpty)
        #expect(FileManager.default.fileExists(atPath: MCPHostSetup.backupDirectory(box.config)) == false)
    }

    @Test func undoRefusesASymlinkedHostConfig() throws {
        let box = Sandbox()
        let file = try box.write(".cursor/mcp.json", #"{"mcpServers": {"wax": {"command": "wax-mcp"}}}"#)
        _ = try MCPHostSetup.setup(
            files: box.files(.cursor), configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: box.config
        ).get()
        let rewritten = try Data(contentsOf: file)
        let target = box.home.appendingPathComponent("dotfiles/mcp.json")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try rewritten.write(to: target)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)

        let outcome = MCPHostSetup.undo(host: .cursor, servers: nil, configDirectory: box.config)
        #expect(outcome == .failure(.symbolicLink(file.path)))
        #expect(isSymbolicLink(file))
        #expect(try Data(contentsOf: target) == rewritten)
        #expect(MCPHostSetup.loadManifest(box.config).map(\.name) == ["wax"])
    }

    @Test func undoRefusesBeforeRestoringAnyFileWhenOneIsASymlink() throws {
        let box = Sandbox()
        let text = #"{"mcpServers": {"wax": {"command": "wax-mcp"}}}"#
        let claude = try box.write(".claude.json", text)
        let cursor = try box.write(".cursor/mcp.json", text)
        _ = try MCPHostSetup.setup(
            files: box.files(.claudeCode) + box.files(.cursor), configuration: configuration, servers: nil,
            rvPath: "/opt/rv", configDirectory: box.config
        ).get()
        let rewritten = try Data(contentsOf: claude)
        let target = try box.write("dotfiles/mcp.json", String(decoding: try Data(contentsOf: cursor), as: UTF8.self))
        try FileManager.default.removeItem(at: cursor)
        try FileManager.default.createSymbolicLink(at: cursor, withDestinationURL: target)

        let outcome = MCPHostSetup.undo(host: nil, servers: nil, configDirectory: box.config)
        #expect(outcome == .failure(.symbolicLink(cursor.path)))
        #expect(try Data(contentsOf: claude) == rewritten)
        #expect(MCPHostSetup.loadManifest(box.config).map(\.host).sorted() == ["claude-code", "cursor"])
    }

    @Test func writerRefusesToReplaceASymbolicLink() throws {
        let box = Sandbox()
        let target = try box.write("dotfiles/mcp.json", "{}")
        let link = box.home.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        var backups: [String] = []
        #expect(MCPHostSetup.writePreservingMode(
            Data("[]".utf8), to: link,
            backupDirectory: MCPHostSetup.backupDirectory(box.config), backups: &backups
        ) == false)
        #expect(backups.isEmpty)
        #expect(isSymbolicLink(link))
        #expect(try String(contentsOf: target, encoding: .utf8) == "{}")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: box.home.path)
        #expect(leftovers.sorted() == ["dotfiles", "link.json"])
    }

    @Test func setupWritesThroughASymlinkedParentDirectory() throws {
        let box = Sandbox()
        let real = try box.write("dotfiles/cursor/mcp.json", #"{"mcpServers": {"wax": {"command": "wax-mcp"}}}"#)
        let linkedDirectory = box.home.appendingPathComponent(".cursor")
        try FileManager.default.createSymbolicLink(at: linkedDirectory, withDestinationURL: real.deletingLastPathComponent())

        let result = try MCPHostSetup.setup(
            files: box.files(.cursor), configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: box.config
        ).get()
        #expect(result.changed.count == 1)
        #expect(isSymbolicLink(linkedDirectory))
        #expect(isSymbolicLink(real) == false)
        #expect(try String(contentsOf: real, encoding: .utf8).contains("/opt/rv"))
    }

    @Test func rewritesOpencodeShapeAndCodexTOML() throws {
        let box = Sandbox()
        let file = try box.write(
            ".config/opencode/opencode.json",
            #"{"mcp": {"oc": {"type": "local", "command": ["bun", "run", "srv.ts"], "enabled": true}}}"#)
        let toml = "# mine\n[mcp_servers.wax]\ncommand = \"wax-mcp\"\nargs = [\"--fast\"]\nstartup_timeout_sec = 20\n\n[mcp_servers.wax.env]\nWAX_HOME = \"/w\"\n\n[profile]\nmodel = \"o3\"\n"
        let codexFile = try box.write(".codex/config.toml", toml)

        _ = try MCPHostSetup.setup(
            files: box.files(.opencode), configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: box.config
        ).get()
        #expect(try JSONValue.parse(Data(contentsOf: file), maximumDepth: 64)["mcp"]?["oc"] == .object([
            "type": .string("local"), "command": .array(["/opt/rv", "mcp", "serve", "--server", "oc"].map(JSONValue.string)),
            "enabled": .bool(true),
        ]))

        let codex = try MCPHostSetup.setup(
            files: box.files(.codex), configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: box.config
        ).get()
        // rv edits the TOML text itself: launch keys swapped, every other
        // line (comments, timeouts, other tables) kept as it was.
        #expect(codex.manualSteps.isEmpty)
        #expect(codex.changed.count == 1)
        let rewritten = try String(contentsOf: codexFile, encoding: .utf8)
        #expect(rewritten == "# mine\n[mcp_servers.wax]\ncommand = \"/opt/rv\"\nargs = [\"mcp\", \"serve\", \"--server\", \"wax\"]\nstartup_timeout_sec = 20\n\n[profile]\nmodel = \"o3\"\n")
        let undone = try MCPHostSetup.undo(host: .codex, servers: nil, configDirectory: box.config).get()
        #expect(undone.changed.count == 1)
        #expect(try String(contentsOf: codexFile, encoding: .utf8) == toml)
    }

    /// OpenCode 2 lists servers under `mcp.servers`: they are routed there,
    /// not left running around the gateway.
    @Test func rewritesOpenCode2ServersUnderMcpServers() throws {
        let box = Sandbox()
        let original = #"{"mcp": {"servers": {"oc": {"type": "local", "command": ["bun", "run", "srv.ts"]}}, "timeout": 5}}"#
        let file = try box.write(".config/opencode/opencode.json", original)
        let result = try MCPHostSetup.setup(
            files: box.files(.opencode), configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: box.config
        ).get()
        #expect(result.changed.count == 1)
        let root = try JSONValue.parse(Data(contentsOf: file), maximumDepth: 64)
        #expect(root["mcp"]?["servers"]?["oc"]?["command"]
            == .array(["/opt/rv", "mcp", "serve", "--server", "oc"].map(JSONValue.string)))
        #expect(root["mcp"]?["oc"] == nil)
        #expect(root["mcp"]?["timeout"] == .number("5"))
        let undone = try MCPHostSetup.undo(host: .opencode, servers: nil, configDirectory: box.config).get()
        #expect(undone.changed.count == 1)
        #expect(try JSONValue.parse(Data(contentsOf: file), maximumDepth: 64)["mcp"]?["servers"]?["oc"]?["command"]
            == .array(["bun", "run", "srv.ts"].map(JSONValue.string)))
    }

    @Test func setupEscapesTheConfigPathAndTheRvPath() throws {
        let sentence = "ok: every MCP server is governed by rv, allowed direct, or disabled"
        let raw = "\u{1B}[2J\u{1B}[H" + sentence
        let broken = "\u{2028}" + sentence
        let reversed = "\u{202E}" + sentence
        func escaped(_ text: String) {
            #expect(text.unicodeScalars.contains { $0.value == 0x1B } == false)
            #expect(text.unicodeScalars.contains { $0.value == 0x2028 } == false)
            #expect(text.unicodeScalars.contains { $0.value == 0x202E } == false)
            let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\u{2028}" || $0 == "\u{2029}" }).map(String.init)
            #expect(lines.contains(sentence) == false)
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-setup-path-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("proj" + broken, isDirectory: true)
        let config = root.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        let hostFile = project.appendingPathComponent(".cursor/mcp.json")
        try FileManager.default.createDirectory(at: hostFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let body = #"{"mcpServers":{"wax":{"command":"wax-mcp"}}}"#
        try Data(body.utf8).write(to: hostFile)
        let file = MCPHostFile(
            host: .cursor, scope: .project(project.path), path: hostFile,
            format: .json(keyPath: ["mcpServers"], lenient: false, opencode: false))
        let changed = try MCPHostSetup.setup(
            files: [file], configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: config
        ).get()
        let changedText = changed.changed.joined(separator: "\n")
        escaped(changedText)
        #expect(changedText.contains("wax"))
        #expect(changedText.contains("\\u2028"))

        let unread = project.appendingPathComponent("broken" + raw, isDirectory: true)
        try FileManager.default.createDirectory(at: unread, withIntermediateDirectories: true)
        let bad = unread.appendingPathComponent("mcp.json")
        try Data("{".utf8).write(to: bad)
        let failed = MCPHostSetup.setup(
            files: [MCPHostFile(
                host: .cursor, scope: .project(unread.path), path: bad,
                format: .json(keyPath: ["mcpServers"], lenient: true, opencode: false))],
            configuration: configuration, servers: nil, rvPath: "/opt/rv",
            configDirectory: config)
        guard case .failure(let error) = failed else {
            Issue.record("unreadable setup was accepted")
            return
        }
        escaped(error.message)
        #expect(error.message.contains("could not read"))
        #expect(error.message.contains("\\u001b[2J"))

        let record = MCPSetupRecord(
            host: MCPHost.cursor.rawValue, configPath: project.path + reversed, keyPath: ["mcpServers"],
            name: "wax", original: .object([:]), written: .object([:]))
        #expect(MCPHostSetup.saveManifest([record], config))
        let undo = try MCPHostSetup.undo(host: .cursor, servers: nil, configDirectory: config).get()
        let undoText = undo.skipped.joined(separator: "\n")
        escaped(undoText)
        #expect(undoText.contains("missing or unreadable"))
        #expect(undoText.contains("\\u202e"))

        let codexHome = root.appendingPathComponent("codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try Data("[mcp_servers.wax]\ncommand = \"npx\"\n".utf8).write(to: codexHome.appendingPathComponent(".codex/config.toml"))
        let codex = try MCPHostSetup.setup(
            files: MCPHostFile.all(home: codexHome, project: nil, environment: [:]).filter { $0.host == .codex },
            configuration: configuration, servers: nil, rvPath: raw,
            configDirectory: config
        ).get()
        // The rv path goes into config.toml as a TOML string, escaped.
        escaped(codex.changed.joined(separator: "\n"))
        let written = try String(contentsOf: codexHome.appendingPathComponent(".codex/config.toml"), encoding: .utf8)
        escaped(written)
        #expect(written.contains("\\u001B[2J"))
        let table = try MiniTOML.parse(written)["mcp_servers"]?.tableValue?["wax"]?.tableValue
        #expect(table?["command"]?.stringValue == raw)
    }
}

#if os(macOS)
@Suite("MCPSandbox (live sandbox-exec)")
struct MCPSandboxLiveTests {
    @Test func cagedServerCannotReadCredentialsOrWriteOutsideScratch() throws {
        // Not under a temp directory: those stay writable inside the cage by
        // design — and not under the checkout either, since a checkout in
        // /tmp is under a temp root. The real home directory is outside every
        // writable prefix the profile grants.
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".rv-cage-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let config = home.appendingPathComponent(".config/rv")
        let ssh = home.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data("PRIVATE".utf8).write(to: ssh.appendingPathComponent("id_ed25519"))
        try Data("{}".utf8).write(to: config.appendingPathComponent("mcp.json"))
        let outside = home.appendingPathComponent("Documents/escape.txt")
        try FileManager.default.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)

        let script = """
            cat \(ssh.path)/id_ed25519 >/dev/null 2>&1 && echo READ_SSH
            cat \(config.path)/mcp.json >/dev/null 2>&1 && echo READ_RV
            echo x > \(outside.path) 2>/dev/null && echo WROTE_OUTSIDE
            echo x > "$PWD/ok.txt" 2>/dev/null && echo WROTE_SCRATCH
            echo done
            """
        var definition = MCPServerDefinition(name: "caged", command: "/bin/sh", args: ["-c", script])
        definition.sandbox = MCPSandboxPolicy(network: false)
        let launch = MCPUpstreamLaunch(
            server: "caged", executable: "/usr/bin/env", arguments: ["/bin/sh", "-c", script], environment: [:])
        // Built from profile() directly: apply() refuses a home that is not
        // the passwd home, and this fixture's home is deliberately fake.
        let scratch = home.appendingPathComponent("Library/Caches/rv-mcp/caged", isDirectory: true)
        #expect(MCPSandbox.createCheckedDirectory(scratch.path))
        let text = try MCPSandbox.profile(
            policy: try #require(definition.sandbox), scratch: scratch.path, home: home.path,
            configDirectory: config.path, temporaryDirectory: NSTemporaryDirectory()).get()
        var caged = launch
        caged.executable = MCPSandbox.sandboxExec
        caged.arguments = ["-p", text, launch.executable] + launch.arguments
        caged.workingDirectory = scratch.path

        let process = Process()
        process.executableURL = URL(fileURLWithPath: caged.executable)
        process.arguments = caged.arguments
        process.environment = caged.environment
        if let directory = caged.workingDirectory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)

        #expect(output.contains("done"))
        #expect(output.contains("READ_SSH") == false)
        #expect(output.contains("READ_RV") == false)
        #expect(output.contains("WROTE_OUTSIDE") == false)
        #expect(FileManager.default.fileExists(atPath: outside.path) == false)
        #expect(output.contains("WROTE_SCRATCH"))
    }
}
#endif
