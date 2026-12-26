import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVSecrets

/// The reviews a person reads before rv signs mcp.json (`rv mcp trust`,
/// `rv mcp import`), and the checks that a review shows every value it signs.
extension MCPReview {
    /// `secrets` is secrets.json as it reads now: it only says which
    /// variables a placeholder sets and where its real value goes.
    public static func trustReview(
        _ configuration: MCPConfiguration,
        secrets: Result<SecretsConfiguration, SecretsConfigurationError> = .success(.empty)
    ) -> String {
        var lines = [
            "mcp.json: default deny for tools without a rule",
            "  unlisted tools deny; local servers need a sandbox; network only through sandbox.hosts",
        ]
        if configuration.toolMode == .search {
            lines.append("  tool mode search: clients see only rv_search_tools and rv_call_tool")
        }
        for server in configuration.servers {
            var rules: [String] = []
            if let remote = server.remote {
                let transport = remote.transport == .sse ? "legacy SSE" : "streamable HTTP"
                let redacted = MCPRedaction.url(remote.url.absoluteString)
                let shown = redacted.leaked ? "\(redacted.display) (credential-like part hidden)" : remote.url.absoluteString
                lines.append("  \(reviewField(server.name)): \(visible(shown)) (remote, \(transport))")
                for name in remote.headers.keys.sorted() {
                    let value = remote.headers[name] ?? ""
                    lines.append("    \(name): \(visible(value))")
                    let secrets = MCPSecretReference.names(in: value) ?? []
                    if secrets.isEmpty == false {
                        lines.append("    \(name) → secret \(secrets.map(visible).joined(separator: ", "))")
                    }
                }
            } else {
                lines.append("  \(reviewField(server.name)): \(quotedReviewFields([server.command] + server.args))")
                lines.append("    command: \(visible(server.command))")
                for arg in server.args {
                    lines.append("    argument: \(visible(arg))")
                }
            }
            if let description = server.description {
                lines.append("    description: \(visible(description))")
            }
            for name in server.environment.keys.sorted() {
                lines.append("    \(name)=\(visible(server.environment[name] ?? ""))")
            }
            for variable in server.secrets.keys.sorted() {
                lines.append("    \(variable) → secret \(visible(server.secrets[variable] ?? ""))")
            }
            lines += placeholderLines(server, secrets: secrets)
            lines += bindingLines(server, indent: "    ")
            let tools = server.tools
            if tools.allow.isEmpty == false { rules.append("allow " + tools.allow.map(visible).joined(separator: ", ")) }
            if tools.ask.isEmpty == false { rules.append("ask " + tools.ask.map(visible).joined(separator: ", ")) }
            if tools.deny.isEmpty == false { rules.append("deny " + tools.deny.map(visible).joined(separator: ", ")) }
            for glob in tools.allow { lines.append("    allow \(visible(glob))") }
            for glob in tools.ask { lines.append("    ask \(visible(glob))") }
            for glob in tools.deny { lines.append("    deny \(visible(glob))") }
            for ruled in tools.rules { rules.append("\(ruled.decision.rawValue) \(visible(ruled.rule.summary))") }
            rules.append("other tools deny")
            if let sandbox = server.sandbox {
                for path in sandbox.writable {
                    lines.append("    writable: \(visible(path))")
                }
                if sandbox.hosts.isEmpty == false {
                    rules.append("network only to " + sandbox.hosts.map(visible).joined(separator: ", "))
                    for host in sandbox.hosts { lines.append("    host \(visible(host))") }
                    lines += allowedIPLines(sandbox)
                    if sandbox.allowedIPs.isEmpty == false {
                        rules.append(
                            "private networks for " + sandbox.allowedIPs.keys.sorted().map(visible).joined(separator: ", ")
                                + " (loosens public-only)")
                    }
                    if sandbox.enforcement == .audit {
                        rules.append("audit: other hosts are allowed and logged")
                        lines.append("    sandbox enforcement audit")
                    }
                } else if sandbox.network == false {
                    rules.append("no network")
                }
            } else if server.remote == nil {
                rules.append("no sandbox")
            }
            if server.remote == nil { lines += sandboxLines(server, indent: "    ") }
            if rules.isEmpty == false { lines.append("    " + rules.joined(separator: " · ")) }
        }
        if configuration.direct.isEmpty == false {
            lines.append("  direct: " + quotedReviewFields(configuration.direct))
        }
        if configuration.blocked.isEmpty == false {
            lines.append("  blocked: " + quotedReviewFields(configuration.blocked))
        }
        return lines.joined(separator: "\n")
    }

    /// Each placeholder a server gets, then what it sets and where the real
    /// value goes: the server holds only the placeholder.
    public static func placeholderLines(
        _ server: MCPServerDefinition, secrets: Result<SecretsConfiguration, SecretsConfigurationError>
    ) -> [String] {
        server.placeholders.flatMap { name -> [String] in
            ["    placeholder \(visible(name))", "      " + placeholderDetail(name, secrets: secrets)]
        }
    }

    public static func placeholderDetail(
        _ name: String, secrets: Result<SecretsConfiguration, SecretsConfigurationError>
    ) -> String {
        guard case .success(let loaded) = secrets else { return "secrets.json unreadable: variables and upstream unknown" }
        guard let secret = loaded.secret(named: name) else { return "not defined in secrets.json: serve refuses this server" }
        guard let upstream = MCPPlaceholderPlanning.upstream(secret) else {
            return "environment delivery: serve refuses this server"
        }
        if SecretPlaceholderBroker.isHostEnvironmentSourced(secret) {
            return "read from rv's own environment: serve refuses this server"
        }
        let variables = secret.stagedVariables.map(visible).joined(separator: ", ")
        return "sets \(variables) · real value only to \(visible(MCPPlaceholderPlanning.origin(upstream)))"
    }

    /// Why `rv mcp trust` signs nothing: the signature covers mcp.json, not
    /// secrets.json, so a review that cannot say where a placeholder's real
    /// value goes is not one to sign.
    public static func placeholderSigningRefusal(
        _ configuration: MCPConfiguration, secrets: Result<SecretsConfiguration, SecretsConfigurationError>
    ) -> String? {
        for server in configuration.servers where server.placeholders.isEmpty == false {
            guard case .success(let loaded) = secrets else {
                return "secrets.json cannot be read, so the review cannot say where \(visible(server.name))'s "
                    + "placeholders go; nothing signed"
            }
            for name in server.placeholders where loaded.secret(named: name) == nil {
                return "secrets.json does not define placeholder \(visible(name)) of \(visible(server.name)); nothing signed"
            }
        }
        return nil
    }

    /// One stderr line per placeholder of a server once it runs bound: the
    /// secret, the variables it set and the upstream that gets the value,
    /// from the definitions its lease staged.
    public static func placeholderBindingLog(server: String, definitions: [SecretDefinition]) -> [String] {
        let staged = SecretsConfiguration(secrets: definitions)
        return definitions.map { definition in
            "MCP server \(visible(server)): placeholder \(visible(definition.name)) "
                + placeholderDetail(definition.name, secrets: .success(staged))
        }
    }

    /// Every server that will be signed: command, arguments, tool policy, env
    /// bindings, secret bindings, and every allow, ask, and deny name.
    /// The digest is of that whole text. Nothing is clipped. `routes` are
    /// the host config rewrites `rv mcp add` makes after the import, so one
    /// confirmation covers both.
    public static func importPresenceReview(
        servers: [MCPServerDefinition], routes: [String] = []
    ) -> (shown: String, reason: String) {
        let policy = "ask before every tool"
        let lines = servers.flatMap { server -> [String] in
            let command = reviewField(server.name) + ": " + quotedReviewFields([server.command] + server.args)
            return ["\(command) (\(policy))"] + bindingLines(server) + sandboxLines(server)
                + reviewedServerLines(server)
        }
        let body = (["tools: \(policy)"] + lines + routes).joined(separator: "\n")
        let digest = RVDigest.sha256Hex(Array(body.utf8))
        return (body + "\nsha256 \(digest)\n", "rv: import sha256 \(digest)\n\(body)")
    }

    public static func reviewedServerLines(_ server: MCPServerDefinition) -> [String] {
        var lines: [String] = []
        if let remote = server.remote {
            let transport = remote.transport == .sse ? "legacy SSE" : "streamable HTTP"
            let shown = MCPRedaction.url(remote.url.absoluteString)
            let address = shown.leaked ? shown.display : remote.url.absoluteString
            lines.append("  \(server.name): \(visible(address)) (remote, \(transport))")
            for name in remote.headers.keys.sorted() {
                let value = remote.headers[name] ?? ""
                lines.append("    \(name): \(visible(value))")
                let secrets = MCPSecretReference.names(in: value) ?? []
                if secrets.isEmpty == false {
                    lines.append("    \(name) → secret \(secrets.map(visible).joined(separator: ", "))")
                }
            }
        } else {
            lines.append("  \(server.name): \(visible(server.command))")
            lines.append("    command: \(visible(server.command))")
        }
        if let description = server.description {
            lines.append("    description: \(visible(description))")
        }
        for name in server.environment.keys.sorted() {
            lines.append("    \(name)=\(visible(server.environment[name] ?? ""))")
        }
        for variable in server.secrets.keys.sorted() {
            if let name = server.secrets[variable] {
                lines.append("    \(variable) → secret \(visible(name))")
            }
        }
        for arg in server.args {
            lines.append("    argument: \(visible(arg))")
            for name in MCPSecretReference.names(in: arg) ?? [] {
                lines.append("    argument → secret \(visible(name))")
            }
        }
        for glob in server.tools.allow { lines.append("    allow \(visible(glob))") }
        for glob in server.tools.ask { lines.append("    ask \(visible(glob))") }
        for glob in server.tools.deny { lines.append("    deny \(visible(glob))") }
        for path in server.sandbox?.writable ?? [] {
            lines.append("    writable: \(visible(path))")
        }
        for host in server.sandbox?.hosts ?? [] {
            lines.append("    host \(visible(host))")
        }
        if server.sandbox?.enforcement == .audit { lines.append("    sandbox enforcement audit") }
        if let sandbox = server.sandbox { lines += allowedIPLines(sandbox) }
        for name in server.placeholders {
            lines.append("    placeholder \(visible(name))")
        }
        return lines
    }

    /// What the device owner sees before secrets are stored or mcp.json is signed.
    /// Every literal env value, header, argument, description, writable path,
    /// tool glob, and secret binding is listed. Controls are escaped so a
    /// terminal cannot erase the password. Classified secrets stay in the
    /// Keychain and appear here only as names.
    /// Nothing in the plan is signed unless the review the device owner sees
    /// contains each value in the same spelling the terminal will show.
    public static func reviewShowsEveryLiteral(_ plan: MCPImportPlan, _ review: String) -> Bool {
        guard reviewConceals(review) == false else { return false }
        let lines = Set(review.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
        for server in plan.servers where reviewLists(server, lines: lines, review: review) == false {
            return false
        }
        return true
    }

    /// Nothing is signed unless the trust review lists every value that the
    /// original bytes contain, in the spelling the terminal will show.
    public static func trustReviewShowsEveryLiteral(_ configuration: MCPConfiguration, _ review: String) -> Bool {
        guard reviewConceals(review) == false else { return false }
        let lines = Set(review.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
        for server in configuration.servers where reviewLists(server, lines: lines, review: review) == false {
            return false
        }
        return true
    }

    public static func reviewLists(
        _ server: MCPServerDefinition, lines: Set<String>, review: String
    ) -> Bool {
        if let remote = server.remote {
            let shown = MCPRedaction.url(remote.url.absoluteString)
            if shown.leaked { return false }
            if review.contains(visible(remote.url.absoluteString)) == false { return false }
            for (name, value) in remote.headers where lines.contains("    \(name): \(visible(value))") == false {
                return false
            }
        } else if lines.contains("    command: \(visible(server.command))") == false {
            return false
        }
        if let description = server.description, lines.contains("    description: \(visible(description))") == false {
            return false
        }
        for (name, value) in server.environment where lines.contains("    \(name)=\(visible(value))") == false {
            return false
        }
        for (variable, name) in server.secrets where lines.contains("    \(variable) → secret \(visible(name))") == false {
            return false
        }
        for arg in server.args where lines.contains("    argument: \(visible(arg))") == false {
            return false
        }
        for glob in server.tools.allow where lines.contains("    allow \(visible(glob))") == false { return false }
        for glob in server.tools.ask where lines.contains("    ask \(visible(glob))") == false { return false }
        for glob in server.tools.deny where lines.contains("    deny \(visible(glob))") == false { return false }
        for path in server.sandbox?.writable ?? [] where lines.contains("    writable: \(visible(path))") == false {
            return false
        }
        for host in server.sandbox?.hosts ?? [] where lines.contains("    host \(visible(host))") == false {
            return false
        }
        if server.sandbox?.enforcement == .audit, lines.contains("    sandbox enforcement audit") == false {
            return false
        }
        if let sandbox = server.sandbox {
            for line in allowedIPLines(sandbox) where lines.contains(line) == false { return false }
        }
        for name in server.placeholders where lines.contains("    placeholder \(visible(name))") == false {
            return false
        }
        return true
    }
}
