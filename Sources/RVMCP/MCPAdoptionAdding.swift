import Foundation
import RVIsolation
import RVSecrets

/// Servers the person asked for by name or by copying their setup, which no
/// app has yet: `rv mcp add linear`, or a README's JSON on the clipboard.
extension MCPAdoption {
    /// What a copied setup leaves for the person to fill in: the variable
    /// or header, and the key name rv will look for.
    public struct MissingKey: Sendable, Equatable {
        public var server: String
        /// `RESEND_API_KEY`: the name to keep it under.
        public var key: String
    }

    public struct Adding: Sendable {
        public var plan: MCPAdoptionPlan
        /// Keys a server names and rv does not have. The server is added
        /// and starts on its own once the key is kept.
        public var missing: [MissingKey]
    }

    /// The plan that puts `entries` in mcp.json and gives every app on this
    /// Mac rv's one entry. An app's own entry for the same server is
    /// pointed at rv too, so no agent has it twice. Reads `files`, writes
    /// nothing.
    /// - Parameter completing: what the caller knows about a new server (its
    ///   provider's site), given the names of its keys.
    public static func adding(
        _ entries: [MCPHostEntry], installed: [MCPHostEntry], configuration: MCPConfiguration,
        secrets: SecretsConfiguration, files: [MCPHostFile], rvExecutable: String, rvPath: String,
        completing: (MCPServerDefinition) -> MCPServerDefinition = { $0 },
        read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile
    ) -> Result<Adding, MCPSetupError> {
        var filled: [MCPHostEntry] = []
        var wanted: [String: Wanted] = [:]
        for entry in entries {
            let (entry, needs) = withoutBlanks(entry)
            filled.append(entry)
            wanted[entry.name] = needs
        }
        var imports = MCPImport.plan(entries: filled, configuration: configuration, secrets: secrets)
        let kept = Set(secrets.secrets.map(\.name) + imports.secrets.map(\.definition.name))
        var missing: [MissingKey] = []
        for index in imports.servers.indices {
            let name = imports.servers[index].name
            wanted[name]?.fill(&imports.servers[index])
            imports.servers[index] = completing(imports.servers[index])
            // The person added it to use it: its tools run, and their
            // wording is still pinned.
            imports.servers[index].tools.ask = []
            imports.servers[index].tools.allow = ["*"]
            missing += keys(of: imports.servers[index]).filter { kept.contains($0) == false }
                .map { MissingKey(server: name, key: $0) }
        }

        var after = configuration
        after.servers += imports.servers
        let names = Set(imports.servers.map(\.name))
        var unwritable: [String: String] = [:]
        for _ in 0...files.count {
            // Same name, other server in an app: that one stays the app's.
            var surveyed = survey(
                entries: installed, configuration: after, secrets: secrets, rvExecutable: rvExecutable, servers: names,
                unwritable: unwritable, oneEntry: true)
            surveyed.imports = imports
            switch routePreview(
                surveyed, files: files, configuration: configuration, rvPath: rvPath, excluding: unwritable,
                oneEntry: Set(MCPHost.allCases), read: read)
            {
            case .failure(let error): return .failure(error)
            case .success(let preview):
                if preview.unwritable.keys.allSatisfy({ unwritable[$0] != nil }) {
                    return .success(Adding(plan: MCPAdoptionPlan(survey: surveyed, preview: preview), missing: missing))
                }
                unwritable.merge(preview.unwritable) { first, _ in first }
            }
        }
        return .failure(.unreadable(files.first?.path.path ?? ""))
    }

    /// The names of the keys a server is given.
    static func keys(of server: MCPServerDefinition) -> [String] {
        var names = Set(server.secrets.values)
        for value in server.remote?.headers.values ?? [:].values {
            names.formUnion(MCPSecretReference.names(in: value) ?? [])
        }
        return names.sorted()
    }

    /// Whether mcp.json already runs exactly this server under this name.
    public static func hasSame(_ entry: MCPHostEntry, _ configuration: MCPConfiguration) -> Bool {
        configuration.server(named: entry.name).map { isSameServer(entry, $0) } ?? false
    }

    // MARK: Blanks in a copied setup

    /// Where a copied setup said "your key here".
    struct Wanted {
        /// Variable → the key name.
        var variables: [String: String] = [:]
        /// Header → its scheme and the key name.
        var headers: [String: (scheme: String, key: String)] = [:]

        func fill(_ server: inout MCPServerDefinition) {
            for (variable, key) in variables where server.remote == nil { server.secrets[variable] = key }
            for (header, value) in headers { server.remote?.headers[header] = value.scheme + "${secret:\(value.key)}" }
        }
    }

    /// `entry` with its `YOUR_API_KEY` and `${RESEND_API_KEY}` values taken
    /// out, and what goes there. Only names that read as a secret count: a
    /// blank `REGION` is not a key.
    static func withoutBlanks(_ entry: MCPHostEntry) -> (MCPHostEntry, Wanted) {
        var entry = entry
        var wanted = Wanted()
        for (variable, value) in entry.environment where isBlank(value) || MCPRedaction.isReference(value) {
            guard SecretsConfiguration.isVariableName(variable), MCPRedaction.isSecretName(variable) else { continue }
            wanted.variables[variable] = variable
            entry.environment[variable] = nil
        }
        for (header, value) in entry.headers {
            var scheme = "", credential = value
            if let space = value.firstIndex(of: " "), value[..<space].allSatisfy(\.isLetter) {
                scheme = String(value[...space])
                credential = value[value.index(after: space)...].trimmingCharacters(in: .whitespaces)
            }
            guard isBlank(credential) || MCPRedaction.isReference(credential) else { continue }
            wanted.headers[header] = (scheme, variable(in: credential) ?? variable(for: entry.name))
            entry.headers[header] = nil
        }
        return (entry, wanted)
    }

    /// `RESEND_API_KEY` for `${RESEND_API_KEY}`, `$X`, `${env:X}` or `<X>`.
    private static func variable(in text: String) -> String? {
        var name = text.trimmingCharacters(in: CharacterSet(charactersIn: "$<>{}"))
        if name.hasPrefix("env:") { name = String(name.dropFirst(4)) }
        guard SecretsConfiguration.isVariableName(name), name == name.uppercased(), name.contains("_"),
            name.hasPrefix("YOUR") == false
        else { return nil }
        return name
    }

    private static func variable(for server: String) -> String {
        let plain = server.uppercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" }
        return String(plain) + "_API_KEY"
    }

    /// A value a README prints where the person's own goes: `YOUR_API_KEY`,
    /// `<your token>`, `sk-xxxx`, `re_…`, or nothing at all.
    static func isBlank(_ value: String) -> Bool {
        let text = value.trimmingCharacters(in: .whitespaces)
        let lowered = text.lowercased()
        if text.isEmpty || (text.hasPrefix("<") && text.hasSuffix(">")) || (text.hasPrefix("[") && text.hasSuffix("]")) { return true }
        if text.contains("…") || text.hasSuffix("...") || text.contains("***") { return true }
        if ["your_", "your-", "your ", "yourapi", "yourtoken", "my_api", "my-api", "insert", "replace", "changeme", "change_me"]
            .contains(where: lowered.contains) { return true }
        return lowered.contains("xxxx")
    }

    /// An argument a README leaves for the person to fill in: `<path>`,
    /// `/path/to/folder`. rv cannot guess it.
    public static func blankArgument(_ entry: MCPHostEntry) -> String? {
        guard case .stdio(_, let args) = entry.transport else { return nil }
        return args.first { argument in
            (argument.hasPrefix("<") && argument.hasSuffix(">")) || argument.lowercased().hasPrefix("/path/to")
                || argument.lowercased().contains("your_") || argument.lowercased().contains("your-")
        }
    }
}
