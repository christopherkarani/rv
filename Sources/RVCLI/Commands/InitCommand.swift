import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVSecrets

/// Seams for `rv init`: where config lives and how the machine is inspected.
/// Tests inject a temp home and canned files; production probes the real one.
struct InitEnvironment: Sendable {
    var configDirectory: URL
    var home: URL
    var pathDirectories: [String]
    var fileExists: @Sendable (String) -> Bool
    var isExecutableFile: @Sendable (String) -> Bool

    static func live(home: HomeDirectory) -> InitEnvironment {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return InitEnvironment(
            configDirectory: RVPolicyPaths.configDirectory(home: home),
            home: URL(fileURLWithPath: home.rawValue, isDirectory: true),
            pathDirectories: path.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") },
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            isExecutableFile: { FileManager.default.isExecutableFile(atPath: $0) }
        )
    }
}

enum InitRun {
    struct AgentCredential: Sendable {
        var agent: String
        /// Home-relative components; the staged destination joins them with "/".
        var relative: [String]
    }

    /// Credential files `rv init` stages when they exist. Sources are the
    /// installed locations from docs/security/runtime-resource-policy.md; the
    /// destination mirrors the home-relative path into the runtime-private
    /// home. Nothing is invented: a file that is absent is skipped.
    static let knownCredentials: [AgentCredential] = [
        AgentCredential(agent: "claude", relative: [".claude", ".credentials.json"]),
        AgentCredential(agent: "claude", relative: [".claude", "settings.json"]),
        AgentCredential(agent: "claude", relative: [".claude", "settings.local.json"]),
        AgentCredential(agent: "codex", relative: [".codex", "auth.json"]),
        AgentCredential(agent: "codex", relative: [".codex", "config.toml"]),
        AgentCredential(agent: "opencode", relative: [".local", "share", "opencode", "auth.json"]),
        AgentCredential(agent: "muse", relative: [".config", "muse", "auth.json"]),
    ]

    struct Plan: Sendable, Equatable {
        var profile: RuntimeResourceProfile
        var notes: [String]
    }

    /// Builds one profile for `project` without writing anything. `agents`
    /// narrows the profile to those tags; empty detects installed agents.
    /// `secretNames` are wired into the profile's `secrets` as-is: names that
    /// secrets.json does not define fail closed at launch, and the caller
    /// reports each name's defined-status separately.
    static func plan(
        profileID: String, project: String, agents: [String], secretNames: [String],
        environment: InitEnvironment
    ) -> Result<Plan, CommandFailure> {
        guard isProfileID(profileID) else {
            return .failure("profile id must be 1-64 of A-Z a-z 0-9 . _ -")
        }
        for agent in agents where AgentTagValidator.isValid(agent) == false {
            return .failure("agent tag \(DisplayedText.field(agent)) is invalid (1-32 of A-Z a-z 0-9 . _ -)")
        }
        if Set(agents).count != agents.count {
            return .failure("agent tags must be distinct")
        }
        if agents.count > 8 {
            return .failure("at most 8 agent tags")
        }
        let secrets = Array(Set(secretNames)).sorted()
        if secrets.count > 16 {
            return .failure("at most 16 secrets per profile")
        }
        for name in secrets where SecretsConfiguration.isVariableName(name) == false {
            return .failure("\(DisplayedText.field(name)) is not an environment variable name")
        }
        let wanted: [String] = agents.isEmpty ? RuntimeAgentEntries.known : agents
        var links: [RuntimeResourceProfile.ExecutableLink] = []
        var linkedAgents = Set<String>()
        for agent in wanted {
            if let target = executable(agent, environment: environment) {
                links.append(RuntimeResourceProfile.ExecutableLink(name: agent, target: target))
                linkedAgents.insert(agent)
            }
        }
        var credentials: [RuntimeResourceProfile.Credential] = []
        var credentialAgents = Set<String>()
        for known in knownCredentials where wanted.contains(known.agent) {
            let source = known.relative.reduce(environment.home) { $0.appendingPathComponent($1) }.path
            guard environment.fileExists(source) else { continue }
            credentials.append(RuntimeResourceProfile.Credential(
                source: source, destination: known.relative.joined(separator: "/")))
            credentialAgents.insert(known.agent)
        }
        let marks = agents.isEmpty ? linkedAgents.union(credentialAgents).sorted() : agents
        var notes: [String] = []
        if agents.isEmpty {
            if marks.isEmpty {
                notes.append("no agent binaries or credentials detected; the profile serves every launch")
            } else {
                notes.append("detected agents: \(marks.joined(separator: ", "))")
            }
        }
        if agents.isEmpty == false {
            for agent in wanted where linkedAgents.contains(agent) == false && credentialAgents.contains(agent) == false {
                notes.append("no binary or credential found for \(DisplayedText.field(agent)); launch rows may be missing")
            }
        }
        if links.isEmpty && credentials.isEmpty {
            notes.append("no executable links or credentials; add --agent or install the agent first")
        }
        let profile = RuntimeResourceProfile(
            id: profileID, projects: [project], agents: marks,
            executableLinks: links, credentials: credentials, secrets: secrets)
        return .success(Plan(profile: profile, notes: notes))
    }

    /// Appends `profile` to runtime-resources.json. Refuses when the id is
    /// taken; every other profile is left byte-identical. The write
    /// round-trips through the store's own decoder, so only documents the
    /// host would accept are persisted.
    static func writeProfile(
        _ profile: RuntimeResourceProfile, configDirectory: URL
    ) -> Result<Void, CommandFailure> {
        let policy: RuntimeResourcePolicy
        switch RuntimeResourcePolicyStore.load(from: configDirectory) {
        case .failure(let error):
            return .failure(CommandFailure(RuntimeResourcePolicyFile.message(error)))
        case .success(let loaded):
            policy = loaded
        }
        if policy.profiles.contains(where: { $0.id == profile.id }) {
            return .failure(
                "profile \(DisplayedText.field(profile.id)) already exists; pass --profile-id or edit runtime-resources.json")
        }
        var updated = policy
        updated.profiles.append(profile)
        switch RuntimeResourcePolicyFile.write(updated, configDirectory: configDirectory) {
        case .failure(let error):
            return .failure(CommandFailure(RuntimeResourcePolicyFile.message(error)))
        case .success:
            return .success(())
        }
    }

    /// Appends `secret` to profile `profileID`'s staged secrets. Used by
    /// `rv secrets set --profile` after the value is stored.
    static func attachSecret(
        _ secret: String, profileID: String, configDirectory: URL
    ) -> Result<Bool, CommandFailure> {
        let policy: RuntimeResourcePolicy
        switch RuntimeResourcePolicyStore.load(from: configDirectory) {
        case .failure(let error):
            return .failure(CommandFailure(RuntimeResourcePolicyFile.message(error)))
        case .success(let loaded):
            policy = loaded
        }
        guard let index = policy.profiles.firstIndex(where: { $0.id == profileID }) else {
            return .failure(
                "profile \(DisplayedText.field(profileID)) does not exist; run `rv init` to create it")
        }
        if policy.profiles[index].secrets.contains(secret) {
            return .success(false)
        }
        var updated = policy
        updated.profiles[index].secrets.append(secret)
        switch RuntimeResourcePolicyFile.write(updated, configDirectory: configDirectory) {
        case .failure(let error):
            return .failure(CommandFailure(RuntimeResourcePolicyFile.message(error)))
        case .success:
            return .success(true)
        }
    }

    static func executable(_ name: String, environment: InitEnvironment) -> String? {
        for directory in environment.pathDirectories {
            let candidate = (directory as NSString).appendingPathComponent(name)
            if environment.isExecutableFile(candidate) {
                return candidate
            }
        }
        return nil
    }

    static func isProfileID(_ value: String) -> Bool {
        value.isEmpty == false && value.utf8.count <= 64 && value.utf8.allSatisfy {
            ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122)
                || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    /// A project's `.env.schema` is repo-controlled: a cloned repo could
    /// name the user's own vault items. `rv init` only points at it; the
    /// import needs an explicit flag. After a real run the profile exists,
    /// so the suggestion is the command that wires into it.
    static func unimportedSchemaLine(_ schema: URL, profileID: String, dryRun: Bool) -> String {
        let path = shellWord(schema.path)
        let command = dryRun
            ? "rerun with --varlock \(path)"
            : "run: rv secrets import --varlock \(path) --resource-profile \(profileID)"
        return "varlock \(schema.path): found, not imported (a project file cannot bind your secrets); review it, then \(command)"
    }

    static func planText(
        _ plan: Plan, project: String, secretDefined: [String: Bool], varlockLines: [String],
        dryRun: Bool, wrote: Bool
    ) -> String {
        var lines = ["profile \(DisplayedText.field(plan.profile.id)) for \(DisplayedText.field(project))"]
        for link in plan.profile.executableLinks {
            lines.append("  link \(DisplayedText.field(link.name)) -> \(DisplayedText.field(link.target))")
        }
        for credential in plan.profile.credentials {
            lines.append(
                "  credential \(DisplayedText.field(credential.source)) -> \(DisplayedText.field(credential.destination))")
        }
        for name in plan.profile.secrets {
            if secretDefined[name] == true {
                lines.append("  secret \(DisplayedText.field(name)) (defined; staged at launch)")
            } else {
                lines.append(
                    "  secret \(DisplayedText.field(name)) (not defined; run `\(CommandVocabulary.Alias.secretsAdd.invocation) \(name)`)")
            }
        }
        lines += plan.notes.map { "note: \($0)" }
        lines += varlockLines
        if dryRun {
            lines.append("dry run: nothing written")
        } else if wrote {
            lines.append("wrote runtime-resources.json")
        }
        lines.append(nextLine(project: project, profileID: plan.profile.id))
        return lines.joined(separator: "\n") + "\n"
    }

    /// The suggested next command. Linux without boxes suggests the hook
    /// guard, which works there; with them, OpenCode starts in the project.
    static func nextLine(
        project: String, profileID: String, host: BoxHost = .here, boxes: Bool = BoxRun.isOpen(.agents)
    ) -> String {
        switch host {
        case .mac:
            "next: rv opencode --workspace \(shellWord(project)) --resource-profile \(profileID) -- run '...'"
        case .linux where boxes:
            "next: cd \(shellWord(project)) && rv opencode --resource-profile \(profileID) -- run '...'"
        case .linux:
            "next: rv setup (guards your agents through their hooks; rv opencode, which uses this profile, "
                + "runs only on macOS today)"
        }
    }

    /// Quotes a word for the suggested next command when pasting it raw
    /// would split or expand. Displayed paths elsewhere stay unquoted.
    /// Single quotes are the only quoting in which `$`, backticks, and
    /// `;` stay inert; an embedded `'` is written as `'\''`.
    static func shellWord(_ path: String) -> String {
        let safe = path.isEmpty == false && path.allSatisfy { character in
            character.isLetter || character.isNumber
                || "/._-:=%@+,".contains(character)
        }
        if safe { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Fails with the duplicate-id message when `profileID` is already
    /// taken, so callers can refuse before producing any side effect.
    static func ensureProfileCanBeAdded(
        _ profileID: String, configDirectory: URL
    ) -> Result<Void, CommandFailure> {
        switch RuntimeResourcePolicyStore.load(from: configDirectory) {
        case .failure(let error):
            return .failure(CommandFailure(RuntimeResourcePolicyFile.message(error)))
        case .success(let policy):
            if policy.profiles.contains(where: { $0.id == profileID }) {
                return .failure(
                    "profile \(DisplayedText.field(profileID)) already exists; pass --profile-id or edit runtime-resources.json")
            }
            return .success(())
        }
    }
}

struct Init: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "init",
        abstract: "Generate a runtime resource profile for this project.",
        discussion: """
            Inspects installed agent binaries and credential files and appends
            one profile to runtime-resources.json. A project .env.schema is
            only reported; pass --varlock to import it. Launches still name
            the profile explicitly.
            """
    )

    @Option(help: "Project directory. Default: current directory.") var project: String?
    @Option(name: .customLong("profile-id"), help: "Profile id to create. Default: main.") var profileID = "main"
    @Option(name: .customLong("agent"), help: "Serve this agent tag (repeatable). Default: detect installed agents.")
    var agents: [String] = []
    @Option(name: .customLong("secret"), help: "Wire this secret name into the profile (repeatable).")
    var secrets: [String] = []
    @Option(name: .customLong("varlock"), help: "Varlock .env.schema to import. Never read implicitly.")
    var varlock: String?
    @Flag(name: .customLong("dry-run"), help: "Show the plan; write nothing.") var dryRun = false

    func run() throws {
        let ctx = CommandContext.current(command: "init", json: false, robot: false, plain: true, noColor: true)
        let home = try ctx.requireHome()
        let root = URL(fileURLWithPath: project ?? FileManager.default.currentDirectoryPath, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        switch execute(
            root: root, environment: InitEnvironment.live(home: home),
            secretsEnvironment: SecretsEnvironment.live(home: home))
        {
        case .failure(let failure): try ctx.failError("\(failure.message)")
        case .success(let text): ctx.writeStdout(text)
        }
    }

    /// The whole command against injected seams; returns the plan text.
    func execute(
        root: URL, environment: InitEnvironment, secretsEnvironment: SecretsEnvironment
    ) -> Result<String, CommandFailure> {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure("\(DisplayedText.field(root.path)) is not a directory")
        }
        let schemaURL: URL?
        let unimportedSchema: URL?
        if let varlock {
            schemaURL = URL(fileURLWithPath: varlock).standardizedFileURL
            unimportedSchema = nil
            guard FileManager.default.fileExists(atPath: schemaURL?.path ?? "") else {
                return .failure("\(DisplayedText.field(varlock)) does not exist")
            }
        } else {
            schemaURL = nil
            let candidate = root.appendingPathComponent(".env.schema", isDirectory: false)
            unimportedSchema = FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        }
        var varlockLines: [String] = []
        var importedNames: [String] = []
        // Read and plan the schema before any write, so invalid input,
        // a bad plan, or a duplicate profile id fails with nothing
        // imported and nothing written.
        var pendingImport: SecretsRun.VarlockImport?
        if let schemaURL {
            switch SecretsRun.planVarlockImport(path: schemaURL, environment: secretsEnvironment) {
            case .failure(let failure): return .failure(failure)
            case .success(let pending):
                pendingImport = pending
                // Every schema name is defined once the import below has
                // run: fresh names land, existing names already are.
                importedNames = pending.names
                if dryRun {
                    let count = pending.fresh.count
                    varlockLines = ["varlock \(schemaURL.path): would import \(count) secret\(count == 1 ? "" : "s")"]
                        + pending.lines
                }
            }
        }
        let plan: InitRun.Plan
        switch InitRun.plan(
            profileID: profileID, project: root.path, agents: agents,
            secretNames: secrets + importedNames, environment: environment)
        {
        case .failure(let failure): return .failure(failure)
        case .success(let built): plan = built
        }
        if dryRun == false {
            if case .failure(let failure) = InitRun.ensureProfileCanBeAdded(
                profileID, configDirectory: environment.configDirectory)
            {
                return .failure(failure)
            }
            if let pendingImport {
                switch SecretsRun.commitVarlockImport(pendingImport, environment: secretsEnvironment) {
                case .failure(let failure): return .failure(failure)
                case .success(let text):
                    varlockLines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
                }
            }
            if case .failure(let failure) = InitRun.writeProfile(plan.profile, configDirectory: environment.configDirectory) {
                return .failure(failure)
            }
        }
        if let unimportedSchema {
            varlockLines.append(InitRun.unimportedSchemaLine(unimportedSchema, profileID: profileID, dryRun: dryRun))
        }
        let defined: [String: Bool]
        switch SecretsRun.configuration(secretsEnvironment) {
        case .failure:
            defined = Dictionary(uniqueKeysWithValues: plan.profile.secrets.map { ($0, false) })
        case .success(let configuration):
            defined = Dictionary(
                uniqueKeysWithValues: plan.profile.secrets.map { ($0, configuration.secret(named: $0) != nil) })
        }
        return .success(InitRun.planText(
            plan, project: root.path, secretDefined: defined, varlockLines: varlockLines,
            dryRun: dryRun, wrote: dryRun == false))
    }
}
