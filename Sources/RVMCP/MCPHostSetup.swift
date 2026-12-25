#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVFileStore
import RVIsolation
import RVSecrets

/// `rv mcp import`: host entries → mcp.json definitions. Literal credentials
/// (secret-looking env values and flag values) become rv secrets stored in
/// the Keychain and are referenced, never copied into mcp.json.
public struct MCPImportPlan: Sendable {
    public struct NewSecret: Sendable {
        public var definition: SecretDefinition
        public var value: String
    }

    public var servers: [MCPServerDefinition] = []
    public var secrets: [NewSecret] = []
    public var notes: [String] = []
    public var skipped: [(name: String, reason: String)] = []
}

public enum MCPImport {
    /// Pre-hard-flip entry point: imported tools always ask now, so
    /// `allowTools` is accepted so existing callers still compile, and ignored.
    @available(*, deprecated, message: "Imported tools always ask; allowTools is ignored.")
    public static func plan(
        entries: [MCPHostEntry],
        configuration: MCPConfiguration,
        secrets: SecretsConfiguration,
        allowTools: Bool
    ) -> MCPImportPlan {
        plan(entries: entries, configuration: configuration, secrets: secrets)
    }

    public static func plan(
        entries: [MCPHostEntry],
        configuration: MCPConfiguration,
        secrets: SecretsConfiguration
    ) -> MCPImportPlan {
        var plan = MCPImportPlan()
        var takenSecrets = Set(secrets.secrets.map(\.name))
        var takenServers = Set(configuration.servers.map(\.name))
        func secretName(_ preferred: String, server: String) -> String {
            var candidates = [sanitize(preferred), sanitize("\(server)_\(preferred)")]
            candidates += (2...99).map { sanitize("\(server)_\(preferred)_\($0)") }
            let name = candidates.first { takenSecrets.contains($0) == false } ?? sanitize("\(server)_\(UUID().uuidString)")
            takenSecrets.insert(name)
            return name
        }
        for entry in entries {
            if entry.governedServer != nil {
                plan.skipped.append((entry.name, "already routed through rv"))
                continue
            }
            if let reason = entry.unreadable {
                plan.skipped.append((entry.name, reason))
                continue
            }
            guard MCPConfigurationDecoding.isServerName(entry.name) else {
                plan.skipped.append((entry.name, "name is not a valid rv server name"))
                continue
            }
            guard takenServers.contains(entry.name) == false else {
                plan.skipped.append((entry.name, "mcp.json already defines it"))
                continue
            }
            let description = "imported from \(entry.host.rawValue) (\(entry.configPath))"
            guard case .stdio(let command, let args) = entry.transport else {
                guard case .remote(let raw) = entry.transport else { continue }
                switch remoteServer(entry, url: raw, plan: &plan, secretName: secretName) {
                case .failure(let skip): plan.skipped.append((entry.name, skip.reason))
                case .success(let remote):
                    var definition = MCPServerDefinition(name: entry.name, description: description, remote: remote)
                    definition.tools.ask = ["*"]
                    plan.servers.append(definition)
                    takenServers.insert(entry.name)
                }
                continue
            }
            if MCPRedaction.argumentCarriesRefusedSecret(command) {
                plan.skipped.append((entry.name, "the command carries a secret in its URL or path"))
                continue
            }
            // A command line in `command`, a flag there with its value in
            // args, or a flag and value in one arg: a credential in any of
            // them is an argument too, shown by ps.
            if MCPCommandLine.splitWordsCarryCredential(command: command, args: args) {
                plan.skipped.append((entry.name, Self.literalArgumentSkip(host: entry.host)))
                continue
            }
            if args.contains(where: MCPRedaction.argumentCarriesRefusedSecret) {
                plan.skipped.append((entry.name, "an argument carries a secret in its URL or path"))
                continue
            }
            if entry.environment.values.contains(where: MCPRedaction.credentialHidesAnotherSecret) {
                plan.skipped.append((entry.name, "an environment value carries a second secret"))
                continue
            }
            let secretsBefore = plan.secrets.count
            var definition = MCPServerDefinition(name: entry.name, description: description, command: command)
            // Imported servers ask for every tool until the person allows
            // one. Defaults are inert, so this must be an ask glob.
            definition.tools.ask = ["*"]
            // Imported local servers are sealed: no network but the package
            // registry their launcher fetches from, and no reads of keys.
            definition.sandbox = sealedSandbox(command: command, args: args)
            let credentials = Set(MCPRedaction.literalCredentials(entry.environment))
            for (variable, value) in entry.environment.sorted(by: { $0.key < $1.key }) {
                guard SecretsConfiguration.isVariableName(variable) else {
                    plan.notes.append("\(entry.name): dropped env \(variable) (not a variable name)")
                    continue
                }
                if MCPRedaction.isReference(value) {
                    plan.notes.append(
                        "\(entry.name): \(variable) referenced \(value) in the host; rv passes its own environment through, so set \(variable) there")
                } else if credentials.contains(variable) {
                    let name = secretName(variable, server: entry.name)
                    plan.secrets.append(.init(definition: secretDefinition(name, entry), value: value))
                    definition.secrets[variable] = name
                } else {
                    definition.environment[variable] = value
                    // Kept literal so the trust review shows it for signing,
                    // but never silently: the person learns where it sits.
                    if carriesPassword(value) {
                        plan.notes.append(
                            "\(entry.name): \(variable) holds a password, which stays in mcp.json in plaintext; "
                                + "rv secrets add \(variable) moves it into rv's keys")
                    }
                }
            }
            definition.args = templatedArgs(args, entry: entry, plan: &plan, secretName: secretName)
            // rv never passes a secret in a process's arguments (`ps` shows
            // them to every user), so a server that takes its credential
            // as an argument is not imported, and none of its values are
            // stored: a literal credential in its args, a `${VAR}` the
            // host would have expanded there, or a `$VAR` a shell
            // (`sh -c "srv --key $TOKEN"`) expands from its environment.
            if let found = MCPLaunchPlanner.argumentSecret(definition) {
                plan.secrets.removeSubrange(secretsBefore...)
                plan.skipped.append((entry.name, Self.argumentCredentialSkip(
                    found, host: entry.host, referenced: Self.referencedCredential(args, templated: definition.args, found: found))))
                continue
            }
            // A value the templating above does not lift out: it starts with
            // a dash (`--api-key -Ab3…`) or is glued to a short flag (`-a…`).
            if definition.args.contains(where: Self.isDashedCredential) {
                plan.secrets.removeSubrange(secretsBefore...)
                plan.skipped.append((entry.name, Self.literalArgumentSkip(host: entry.host)))
                continue
            }
            plan.servers.append(definition)
            takenServers.insert(entry.name)
        }
        return plan
    }

    struct Skip: Error { var reason: String }

    /// Package launchers and the registries they fetch the server from.
    /// Exact host names only; anything else the server needs, the person
    /// lists in `sandbox.hosts`.
    static let launcherHosts: [String: [String]] = [
        "npx": ["registry.npmjs.org"], "npm": ["registry.npmjs.org"], "pnpm": ["registry.npmjs.org"],
        "pnpx": ["registry.npmjs.org"], "yarn": ["registry.npmjs.org"], "bunx": ["registry.npmjs.org"],
        "bun": ["registry.npmjs.org"],
        "uvx": ["pypi.org", "files.pythonhosted.org"], "uv": ["pypi.org", "files.pythonhosted.org"],
        "pipx": ["pypi.org", "files.pythonhosted.org"],
    ]

    /// The sandbox an imported local server gets: sealed. The network is
    /// closed except for its launcher's package registry, writes go only to
    /// the cage's defaults, and credential stores stay unreadable. rv's
    /// serve refuses a local server with no sandbox where the cage is
    /// enforced, so an unsealed import would only be a server that is off.
    public static func sealedSandbox(command: String, args: [String] = []) -> MCPSandboxPolicy {
        var hosts = launcher(command).flatMap { launcherHosts[$0] } ?? []
        for host in bridgedHosts(command: command, args: args) where hosts.contains(host) == false { hosts.append(host) }
        return MCPSandboxPolicy(network: false, hosts: hosts)
    }

    /// A local bridge to a remote server (`mcp-remote https://host/mcp`,
    /// also run through npx) only works if it can reach that one site: its
    /// host, from the https address in its args, and nothing else.
    static func bridgedHosts(command: String, args: [String]) -> [String] {
        let words = [launcher(command) ?? ""] + args
        guard words.contains(where: { $0 == "mcp-remote" || $0.hasPrefix("mcp-remote@") }) else { return [] }
        return args.compactMap { arg -> String? in
            guard let url = URLComponents(string: arg), url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
                let host = url.host?.lowercased(), host.isEmpty == false, host.contains("*") == false
            else { return nil }
            return host
        }.prefix(1).map { $0 }
    }

    /// Directories a launcher named by absolute path may sit in.
    static let launcherDirectories: Set<String> = [
        "/bin", "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin", "/opt/local/bin",
    ]

    /// The launcher `command` names: a bare name (`npx`, found on `PATH`),
    /// or an absolute path directly in a system bin directory
    /// (`/opt/homebrew/bin/uvx`). Anything else (`./npx`, `/tmp/x/npx`,
    /// `bin/uv`) gets no registry: a file the person or the agent can
    /// write, merely named like a launcher, must not open the network.
    static func launcher(_ command: String) -> String? {
        if command.contains("/") == false { return command }
        let path = command as NSString
        guard command.hasPrefix("/"), command.contains("/./") == false, command.contains("/../") == false,
            launcherDirectories.contains(path.deletingLastPathComponent)
        else { return nil }
        return path.lastPathComponent
    }

    /// A connection string that holds a password the name and token
    /// shape miss: `postgres://user:pass@db`, `mongodb+srv://u:p@host`,
    /// `Server=db;User Id=sa;Password=…;`. The import says it stays in
    /// mcp.json in plaintext, instead of keeping quiet about it.
    static func carriesPassword(_ value: String) -> Bool {
        if MCPRedaction.isReference(value) { return false }
        if let scheme = value.range(of: "://") {
            // `scheme://user:pass@host`: a colon before the authority's `@`.
            let authority = value[scheme.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" }
            if let at = authority.lastIndex(of: "@"), authority[..<at].contains(":") { return true }
        }
        return value.split(separator: ";").contains { piece in
            MCPRedaction.namedValueCarriesSecret(piece.trimmingCharacters(in: .whitespaces))
        }
    }

    /// The import line's sealed note: what the sandbox lets the server reach.
    public static func sealedNote(_ sandbox: MCPSandboxPolicy) -> String {
        sandbox.hosts.isEmpty ? "sealed, no network" : "sealed, reaches only " + sandbox.hosts.joined(separator: ", ")
    }

    /// Why a server whose credential is an argument is skipped, and the fix.
    /// `referenced`: the credential arg was a host reference (`${VAR}`).
    static func argumentCredentialSkip(_ found: MCPArgumentSecret, host: MCPHost, referenced: String?) -> String {
        if let variable = referenced {
            let name = MCPDisplayedText.field(variable)
            return "rv does not expand ${\(name)} in args, and a value there is shown by ps to every user; "
                + "remove it from the args in \(host.rawValue)'s config so the server reads $\(name) itself, then rv mcp add"
        }
        if case .expanded(let variable, _) = found {
            let name = MCPDisplayedText.field(variable)
            return "its args expand $\(name), a credential, into a command line where ps shows it to every user; "
                + "have the server read $\(name) itself instead of passing it in args, then rv mcp add"
        }
        return literalArgumentSkip(host: host)
    }

    /// Why a server that passes a literal credential on its command line is skipped, and the fix.
    static func literalArgumentSkip(host: MCPHost) -> String {
        "a credential is in its args, where ps shows it to every user; pass it as an environment variable instead "
            + "(\"env\": {\"API_KEY\": \"...\"} in \(host.rawValue)'s config), then rv mcp add"
    }

    /// The variable a credential arg referenced in the host
    /// (`--token ${GITHUB_TOKEN}`, `--token=$GITHUB_TOKEN`, a bare `$TOKEN`),
    /// or nil. `templated` is `templatedArgs(args)`, one output per arg, and
    /// `found` what `argumentSecret` found in it.
    static func referencedCredential(_ args: [String], templated: [String], found: MCPArgumentSecret) -> String? {
        for (arg, output) in zip(args, templated) {
            let value = arg.hasPrefix("-") ? arg.split(separator: "=", maxSplits: 1).last.map(String.init) ?? arg : arg
            guard MCPRedaction.isReference(value), let variable = MCPArgumentSecret.expandedVariables(in: value).first else {
                continue
            }
            if output.contains("${secret:") { return variable }
            if case .expanded(variable, _) = found { return variable }
        }
        return nil
    }

    /// Credential header values become `${secret:NAME}` (an auth scheme such
    /// as `Bearer ` stays literal); headers that point at host variables or
    /// that rv's transport owns are dropped with a note.
    static func remoteServer(
        _ entry: MCPHostEntry, url raw: String, plan: inout MCPImportPlan, secretName: (String, String) -> String
    ) -> Result<MCPRemoteServer, Skip> {
        guard let url = URL(string: raw) else { return .failure(Skip(reason: "url does not parse")) }
        if let problem = MCPRemoteServer.endpointProblem(url) { return .failure(Skip(reason: "url \(problem)")) }
        if MCPRedaction.url(raw).leaked {
            return .failure(Skip(reason: "the URL carries a credential; move it into a header, then import"))
        }
        guard entry.headers.count <= MCPRemoteServer.maximumHeaders else {
            return .failure(Skip(reason: "more than \(MCPRemoteServer.maximumHeaders) headers"))
        }
        for value in entry.headers.values {
            // The scheme is not always split off: `Bearer%20`, a tab, and U+00A0 stay on the value.
            if MCPRedaction.credentialHidesAnotherSecret(value)
                || MCPRedaction.credentialHidesAnotherSecret(headerCredential(value))
            {
                return .failure(Skip(reason: "a header value carries a second secret"))
            }
        }
        var remote = MCPRemoteServer(url: url, transport: entry.remoteTransport ?? .http)
        for (header, value) in entry.headers.sorted(by: { $0.key < $1.key }) {
            if MCPConfigurationDecoding.isHeaderName(header) == false
                || MCPRemoteServer.managedHeaders.contains(header.lowercased())
                || value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" })
                || value.contains("${secret:")
            {
                plan.notes.append("\(entry.name): dropped header \(header) (rv sets it, or rv cannot carry its value)")
                continue
            }
            if MCPRedaction.isReference(value) {
                plan.notes.append(
                    "\(entry.name): header \(header) referenced \(value) in the host; store it with `\(CommandVocabulary.Alias.secretsAdd.invocation)` and use ${secret:NAME}")
                continue
            }
            var scheme = ""
            var credential = value
            if let space = value.firstIndex(of: " "), value[..<space].allSatisfy(\.isLetter) {
                scheme = String(value[...space])
                credential = value[value.index(after: space)...].trimmingCharacters(in: .whitespaces)
            }
            guard credential.isEmpty == false, MCPRedaction.isSecretName(header) || MCPRedaction.looksLikeToken(credential) else {
                remote.headers[header] = value
                continue
            }
            let name = secretName("\(entry.name)_\(header)", entry.name)
            plan.secrets.append(.init(definition: secretDefinition(name, entry), value: credential))
            remote.headers[header] = scheme + "${secret:\(name)}"
        }
        return .success(remote)
    }

    /// `Bearer <token>` keeps the scheme in the stored header and checks the token.
    private static func headerCredential(_ value: String) -> String {
        guard let space = value.firstIndex(of: " "), value[..<space].allSatisfy(\.isLetter) else { return value }
        return value[value.index(after: space)...].trimmingCharacters(in: .whitespaces)
    }

    /// Credential flag values and bare tokens become `${secret:NAME}`.
    static func templatedArgs(
        _ args: [String], entry: MCPHostEntry, plan: inout MCPImportPlan, secretName: (String, String) -> String
    ) -> [String] {
        var output: [String] = []
        var pendingFlag: String?
        for (index, arg) in args.enumerated() {
            if let flag = pendingFlag, arg.hasPrefix("-") == false {
                let name = secretName("\(entry.name)_\(flagWord(flag))", entry.name)
                plan.secrets.append(.init(definition: secretDefinition(name, entry), value: arg))
                output.append("${secret:\(name)}")
                pendingFlag = nil
                continue
            }
            pendingFlag = nil
            if arg.hasPrefix("-") {
                let body = arg.drop { $0 == "-" }
                if let equals = body.firstIndex(of: "=") {
                    let flag = String(body[..<equals])
                    let value = String(body[body.index(after: equals)...])
                    if (MCPRedaction.isSecretName(flag) || MCPRedaction.looksLikeToken(value)), value.isEmpty == false {
                        let name = secretName("\(entry.name)_\(flagWord(flag))", entry.name)
                        plan.secrets.append(.init(definition: secretDefinition(name, entry), value: value))
                        output.append(String(arg[arg.startIndex..<equals]) + "=${secret:\(name)}")
                        continue
                    }
                } else if MCPRedaction.isSecretName(String(body)) {
                    pendingFlag = arg
                }
                output.append(arg)
            } else if arg.contains("://"), MCPRedaction.url(arg).leaked {
                let name = secretName("\(entry.name)_ARG_\(index + 1)", entry.name)
                plan.secrets.append(.init(definition: secretDefinition(name, entry), value: arg))
                output.append("${secret:\(name)}")
            } else if MCPRedaction.looksLikeToken(arg) {
                let name = secretName("\(entry.name)_ARG_\(index + 1)", entry.name)
                plan.secrets.append(.init(definition: secretDefinition(name, entry), value: arg))
                output.append("${secret:\(name)}")
            } else {
                output.append(arg)
            }
        }
        return output
    }

    /// A token that reads like a flag: `-Ab3…` as a flag's value, or
    /// `-a<token>`. `templatedArgs` reads `--flag=value`, but not a URL there
    /// that holds a password (`--db=postgres://u:p@h`), so that counts too.
    static func isDashedCredential(_ arg: String) -> Bool {
        guard arg.hasPrefix("-") else { return false }
        guard let equals = arg.firstIndex(of: "=") else { return MCPRedaction.looksLikeToken(flagWord(arg)) }
        let value = String(arg[arg.index(after: equals)...])
        return value.contains("://") && MCPRedaction.url(value).leaked
    }

    static func flagWord(_ flag: String) -> String {
        String(flag.drop { $0 == "-" })
    }

    static func secretDefinition(_ name: String, _ entry: MCPHostEntry) -> SecretDefinition {
        SecretDefinition(
            name: name, description: "MCP \(entry.name) credential imported from \(entry.host.rawValue)",
            source: .keychain(service: SecretKeychain.service, account: name), delivery: .environment)
    }

    /// Uppercase variable-name form: `context7 api-key` → `CONTEXT7_API_KEY`.
    static func sanitize(_ raw: String) -> String {
        var name = String(raw.uppercased().map { $0.isLetter || $0.isNumber ? $0 : "_" })
        while name.contains("__") { name = name.replacingOccurrences(of: "__", with: "_") }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if name.first?.isNumber != false { name = "MCP_" + name }
        return String(name.prefix(64))
    }
}

/// One host entry `rv mcp setup` rewrote, kept so `--undo` can put it back.
public struct MCPSetupRecord: Sendable, Equatable {
    public var host: String
    public var configPath: String
    public var keyPath: [String]
    public var name: String
    public var original: JSONValue
    public var written: JSONValue
}

public struct MCPSetupResult: Sendable, Equatable {
    public var changed: [String] = []
    public var skipped: [String] = []
    public var manualSteps: [String] = []
    /// Copies of host config files taken before rv rewrote them.
    public var backups: [String] = []
}

public indirect enum MCPSetupError: Error, Sendable, Equatable, CustomStringConvertible {
    /// `"\(error)"` prints `message`, never the case name.
    public var description: String { message }

    case unreadable(String)
    case hasComments(String)
    case writeFailed(String)
    case manifest(String)
    case symbolicLink(String)
    /// The config already has an entry named `rv` that is not rv's.
    case taken(String)
    /// The file is not the bytes the owner confirmed a rewrite of.
    case changed(String)
    /// Something was already written when `cause` stopped the run; `applied` is what landed.
    case partial(applied: MCPSetupResult, cause: MCPSetupError)

    public var message: String {
        switch self {
        case .unreadable(let path): "could not read \(MCPDisplayedText.field(path))"
        case .hasComments(let path): "\(MCPDisplayedText.field(path)) has comments or trailing commas rv would lose; edit it by hand"
        case .writeFailed(let path): "could not write \(MCPDisplayedText.field(path))"
        case .manifest(let reason): "setup manifest: \(reason)"
        case .symbolicLink(let path):
            "\(MCPDisplayedText.field(path)) is a symbolic link; rv will not replace a symlinked config, so edit its target by hand"
        case .changed(let path): "\(MCPDisplayedText.field(path)) changed since you confirmed"
        case .taken(let path): "\(MCPDisplayedText.field(path)) already has another server named rv"
        case .partial(_, let cause): cause.message
        }
    }
}

/// `rv mcp setup` / `--undo`: point host entries at `rv mcp serve --server NAME`.
public enum MCPHostSetup {
    public static let manifestName = "mcp-setup.json"

    public static func gatewayEntry(rvPath: String, server: String, original: JSONObject, opencode: Bool) -> JSONValue {
        var entry = JSONObject()
        if opencode {
            entry["type"] = .string("local")
            entry["command"] = .array([rvPath, "mcp", "serve", "--server", server].map(JSONValue.string))
            // A server turned off in the host stays off there.
            entry["enabled"] = .bool(original["enabled"]?.boolValue != false)
            return .object(entry)
        }
        if original["type"] != nil { entry["type"] = .string("stdio") }
        // The gateway is always a stdio command, so a host `transport`
        // marker becomes "stdio" (a remote value would be left without its
        // url). Other unmodelled metadata (Muse: mode) is kept as is.
        if original["transport"] != nil { entry["transport"] = .string("stdio") }
        if let mode = original["mode"] { entry["mode"] = mode }
        for key in ["disabled", "enabled"] { if let state = original[key] { entry[key] = state } }
        entry["command"] = .string(rvPath)
        entry["args"] = .array(["mcp", "serve", "--server", server].map(JSONValue.string))
        return .object(entry)
    }

    public static func setup(
        files: [MCPHostFile],
        configuration: MCPConfiguration,
        servers filter: Set<String>?,
        rvPath: String,
        configDirectory: URL,
        read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile
    ) -> Result<MCPSetupResult, MCPSetupError> {
        let snapshots = files.map {
            MCPHostSnapshot(file: $0, state: MCPFileState(contents: read($0.path), isSymbolicLink: isSymbolicLink($0.path)))
        }
        let plan = plan(
            snapshots: snapshots, manifest: loadManifest(configDirectory), configuration: configuration,
            servers: filter, rvPath: rvPath)
        switch plan {
        case .failure(let error): return .failure(error)
        case .success(let plan):
            return apply(plan, write: diskWriter(configDirectory), saveManifest: { saveManifest($0, configDirectory) })
        }
    }

    public static func undo(
        host: MCPHost?,
        servers filter: Set<String>?,
        configDirectory: URL,
        read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile
    ) -> Result<MCPSetupResult, MCPSetupError> {
        let records = loadManifest(configDirectory)
        var states: [String: MCPFileState] = [:]
        for record in records where (host == nil || record.host == host?.rawValue) && wanted(record.name, filter) {
            let url = URL(fileURLWithPath: record.configPath)
            states[record.configPath] = states[record.configPath]
                ?? MCPFileState(contents: read(url), isSymbolicLink: isSymbolicLink(url))
        }
        switch planUndo(manifest: records, snapshots: states, host: host, servers: filter) {
        case .failure(let error): return .failure(error)
        case .success(let plan):
            return apply(plan, write: diskWriter(configDirectory), saveManifest: { saveManifest($0, configDirectory) })
        }
    }

    static func diskWriter(_ configDirectory: URL) -> HostWriter {
        { url, data in
            var backups: [String] = []
            guard writePreservingMode(
                data, to: url, backupDirectory: backupDirectory(configDirectory), backups: &backups)
            else { return nil }
            return backups
        }
    }

    /// The Codex command that points its `name` entry at rv's gateway: rv
    /// does not rewrite TOML, so the person runs this instead.
    /// `server` is the name mcp.json gives it, which a rename makes different.
    static func codexStep(name: String, server: String, rvPath: String) -> String {
        let name = shellQuote(name)
        let rv = shellQuote(MCPDisplayedText.field(rvPath))
        return "codex mcp remove \(name) && codex mcp add \(name) -- \(rv) mcp serve --server \(shellQuote(server))"
    }

    /// Single quotes, with an embedded `'` written as `'\''`.
    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func wanted(_ name: String, _ filter: Set<String>?) -> Bool {
        filter.map { $0.contains(name) } ?? true
    }

    static func value(at path: [String], in root: JSONValue) -> JSONValue? {
        var node: JSONValue? = root
        for key in path { node = node?[key] }
        return node
    }

    static func replacing(_ path: [String], in root: JSONValue, with value: JSONValue) -> JSONValue? {
        guard let key = path.first else { return value }
        guard var object = root.objectValue, let child = object[key] else { return nil }
        guard let replaced = replacing(Array(path.dropFirst()), in: child, with: value) else { return nil }
        object[key] = replaced
        return .object(object)
    }

    /// `replacing`, making the objects on `path` that are missing (or null).
    /// Nil when some other value is in the way: it is the person's, and stays.
    static func setting(_ path: [String], in root: JSONValue?, to value: JSONValue) -> JSONValue? {
        var object = JSONObject()
        if let root, root != .null {
            guard let existing = root.objectValue else { return nil }
            object = existing
        }
        guard let key = path.first else { return value }
        guard let child = setting(Array(path.dropFirst()), in: object[key], to: value) else { return nil }
        object[key] = child
        return .object(object)
    }

    /// Whether the leaf itself is a link; links in parent directories are fine.
    static func isSymbolicLink(_ url: URL) -> Bool {
        var info = stat()
        // unsafe: lstat gets the path as a C string and a pointer to the local `info`.
        return unsafe lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    /// Temp file + rename in the same directory, keeping the original mode.
    /// Refuses a symlinked leaf: the rename would replace the link itself.
    /// The replaced bytes are kept first (`ConfigBackup`) under
    /// `backupDirectory`, never beside the file: project-scoped configs
    /// (`.mcp.json`, `.cursor/mcp.json`) sit in a repository, and a sibling
    /// copy would escape their ignore patterns with the original credentials.
    /// That copy's path is appended to `backups`.
    static func writePreservingMode(
        _ data: Data, to url: URL, backupDirectory: String, backups: inout [String]
    ) -> Bool {
        guard isSymbolicLink(url) == false else { return false }
        var info = stat()
        // unsafe: lstat/rename/unlink get paths as C strings that live for the call, and lstat the local
        // `info`.
        let mode = unsafe lstat(url.path, &info) == 0 ? info.st_mode & 0o777 : 0o600
        let backup: String?
        do {
            backup = try ConfigBackup.preserve(url.path, before: data, directory: backupDirectory)
        } catch {
            return false
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).rv-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: mode]),
            unsafe rename(temporary.path, url.path) == 0
        else {
            unsafe unlink(temporary.path)
            return false
        }
        if let backup { backups.append(backup) }
        return true
    }

    /// The entries rv points at its gateway now (`mcp-setup.json`), for
    /// uninstall's count and its give-back step.
    public static func adoptedRecords(configDirectory: URL) -> [MCPSetupRecord] {
        loadManifest(configDirectory)
    }

    public static func backupDirectory(_ configDirectory: URL) -> String {
        configDirectory.appendingPathComponent("backups").path
    }

    static func manifestURL(_ configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent(manifestName)
    }

    static func loadManifest(_ configDirectory: URL) -> [MCPSetupRecord] {
        guard case .success(let data?) = OwnerOnlyFile.read(manifestURL(configDirectory), maximumBytes: 8 * 1024 * 1024),
            let root = try? JSONValue.parse(data, maximumDepth: 160),
            let items = root["records"]?.arrayValue
        else { return [] }
        return items.compactMap { item in
            guard let host = item["host"]?.stringValue, let path = item["configPath"]?.stringValue,
                let keyPath = item["keyPath"]?.stringArray, let name = item["name"]?.stringValue,
                let original = item["original"], let written = item["written"]
            else { return nil }
            return MCPSetupRecord(host: host, configPath: path, keyPath: keyPath, name: name, original: original, written: written)
        }
    }

    static func saveManifest(_ records: [MCPSetupRecord], _ configDirectory: URL) -> Bool {
        let root = JSONValue.object([
            "version": .int(1),
            "records": .array(records.map { record in
                .object([
                    "host": .string(record.host), "configPath": .string(record.configPath),
                    "keyPath": .array(record.keyPath.map(JSONValue.string)), "name": .string(record.name),
                    "original": record.original, "written": record.written,
                ])
            }),
        ])
        return OwnerOnlyFile.write(Data(root.prettyText.utf8), to: manifestURL(configDirectory))
    }
}
