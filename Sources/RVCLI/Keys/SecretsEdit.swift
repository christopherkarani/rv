import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy

/// `rv secrets edit NAME --allow RULE`: change a key's allow rules after it
/// was defined, as the owner, with the diff shown first. The only other way
/// was a hand edit of secrets.json, a file agents cannot touch.
enum SecretsEditRun {
    /// What an edit would change: the rules kept, added and removed, and
    /// the configuration with the edit applied.
    struct Plan: Equatable {
        var name: String
        var host: String
        var before: [GatewayAllowance]
        var after: [GatewayAllowance]
        var added: [GatewayAllowance]
        var removed: [GatewayAllowance]
        var updated: SecretsConfiguration

        var changes: Bool { added.isEmpty == false || removed.isEmpty == false }
        var kept: [GatewayAllowance] { before.filter { removed.contains($0) == false } }
    }

    enum Refusal: Error, Equatable {
        case unknown(String)
        /// Delivered as an environment variable: no gateway, no rules.
        case noRules(String)
        case notOnFile(name: String, rule: String)
        /// Removing every rule would allow any method and path.
        case wouldAllowAny(String)
        case invalid(String)
    }

    /// The edit, checked against what is on file. Nothing is written.
    static func plan(
        _ configuration: SecretsConfiguration, name: String, allow: [GatewayAllowance], remove: [GatewayAllowance]
    ) -> Result<Plan, Refusal> {
        guard let index = configuration.secrets.firstIndex(where: { $0.name == name }) else {
            return .failure(.unknown(name))
        }
        var secret = configuration.secrets[index]
        let before: [GatewayAllowance]
        let host: String
        switch secret.delivery {
        case .environment: return .failure(.noRules(name))
        case .gateway(let binding):
            before = binding.allow
            host = binding.upstream.host ?? binding.upstream.absoluteString
        case .awsSigV4(let binding):
            before = binding.allow
            host = binding.upstream.host ?? binding.upstream.absoluteString
        }
        for rule in remove where before.contains(rule) == false {
            return .failure(.notOnFile(name: name, rule: rule.text))
        }
        var added: [GatewayAllowance] = []
        for rule in allow where before.contains(rule) == false && added.contains(rule) == false {
            added.append(rule)
        }
        let removed = before.filter(remove.contains)
        let after = before.filter { remove.contains($0) == false } + added
        if after.isEmpty, before.isEmpty == false { return .failure(.wouldAllowAny(name)) }
        guard after.count <= GatewayAllowance.maximumEntries else {
            return .failure(.invalid("a key may have at most \(GatewayAllowance.maximumEntries) allow rules"))
        }
        switch secret.delivery {
        case .environment: break
        case .gateway(var binding):
            binding.allow = after
            secret.delivery = .gateway(binding)
        case .awsSigV4(var binding):
            binding.allow = after
            secret.delivery = .awsSigV4(binding)
        }
        var updated = configuration
        updated.secrets[index] = secret
        // The same checks a load applies (AWS read-only on query-protocol services, …).
        switch SecretsConfiguration.decode(updated.encoded()) {
        case .failure(let error): return .failure(.invalid(error.message))
        case .success(let normalized): updated = normalized
        }
        return .success(Plan(
            name: name, host: host, before: before, after: after, added: added, removed: removed, updated: updated))
    }

    static func message(_ refusal: Refusal, names: [String]) -> (text: String, exitCode: Int32) {
        switch refusal {
        case .unknown(let name):
            return (KeyNames.unknown(name, among: names, list: listCommand), KeyNames.notFoundExitCode)
        case .noRules(let name):
            return (
                "\(CommandVocabulary.Glyph.stopped.rawValue) \(DisplayedText.field(name)) goes in as an environment variable, "
                    + "so it has no rules to change.\n", 1)
        case .notOnFile(let name, let rule):
            return (
                "\(CommandVocabulary.Glyph.stopped.rawValue) \(DisplayedText.field(name)) has no rule \(DisplayedText.field(rule)). Nothing changed.\n"
                    + "\(CommandVocabulary.Glyph.next.rawValue) \(describeCommand)\n", 1)
        case .wouldAllowAny(let name):
            return (
                "\(CommandVocabulary.Glyph.stopped.rawValue) That would leave \(DisplayedText.field(name)) with no rules, "
                    + "which allows any method and path. Nothing changed.\n", 1)
        case .invalid(let reason):
            return ("rv secrets edit: \(reason)\n", 1)
        }
    }

    /// The command that lists the keys rv keeps.
    static var listCommand: String { "\(CommandVocabulary.Command.secrets.invocation) list" }
    static var describeCommand: String { "\(CommandVocabulary.Command.secrets.invocation) describe" }

    /// v6's diff: the host, the rules that stay, `+` and `-` for the change.
    /// A key that had no rules allowed any method and path, so a first rule
    /// narrows it, and the diff says so.
    static func diffText(_ plan: Plan) -> String {
        var lines = ["\(CommandVocabulary.Glyph.rv.rawValue) rv \(DisplayedText.field(plan.name)) → \(DisplayedText.field(plan.host))"]
        lines += plan.kept.map { "    \(DisplayedText.field($0.text))" }
        if plan.before.isEmpty, plan.added.isEmpty == false { lines.append("  - any method and path") }
        lines += plan.removed.map { "  - \(DisplayedText.field($0.text))" }
        lines += plan.added.map { rule in
            let note = self.note(rule).map { "  \($0)" } ?? ""
            return "  + \(DisplayedText.field(rule.text))\(note)"
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Plain hints for a rule that allows more than it looks: any method,
    /// wildcard segments, GraphQL. Joined with ` · `.
    static func note(_ rule: GatewayAllowance) -> String? {
        guard case .rule(let access) = rule else { return nil }
        var notes: [String] = []
        if access.methods == nil { notes.append("any method") }
        let segments = access.path.split(separator: "/", omittingEmptySubsequences: true)
        if let deep = segments.firstIndex(of: "**") {
            let below = segments[..<deep].joined(separator: "/")
            notes.append(below.isEmpty ? "any path" : "any path under /\(below)")
        } else if segments.contains(where: { $0.contains("*") }) {
            notes.append("matches more than one path")
        }
        if access.path.hasSuffix("/graphql") { notes.append("reads and writes look the same here") }
        return notes.isEmpty ? nil : notes.joined(separator: " · ")
    }

    /// The owner check's summary: the names and the rules, never a value.
    static func ownerSummary(_ plan: Plan) -> String {
        var parts: [String] = []
        if plan.added.isEmpty == false { parts.append("allow " + plan.added.map(\.text).joined(separator: ", ")) }
        if plan.removed.isEmpty == false { parts.append("stop allowing " + plan.removed.map(\.text).joined(separator: ", ")) }
        return "change \(plan.name)'s rules: " + parts.joined(separator: "; ")
    }

    /// After the write. The gateway reads a key's rules when a run starts,
    /// so runs already going keep the rules they started with.
    static func savedText(_ secret: SecretDefinition) -> String {
        "\(CommandVocabulary.Glyph.done.rawValue) Saved. New runs use it; agents already running keep the old rules until they restart.\n"
            + SecretsRun.nextStep(secret, inProfile: false)
    }

    static func unchangedText(_ plan: Plan) -> String {
        "\(CommandVocabulary.Glyph.done.rawValue) \(DisplayedText.field(plan.name)) already has "
            + (plan.before.isEmpty ? "no rules" : plan.before.map(\.text).joined(separator: "; "))
            + ". Nothing changed.\n"
    }

    /// `rv secrets edit`: check, show the diff, ask the owner, write. Every
    /// refusal changes nothing. Returns the exit code.
    static func run(
        name: String, allow: [GatewayAllowance], remove: [GatewayAllowance], secrets: SecretsEnvironment,
        owner: KeyOwnerSteps
    ) async -> Int32 {
        let command = "\(CommandVocabulary.Command.secrets.invocation) edit"
        let planned: Plan
        switch load(secrets).flatMap({ configuration in
            plan(configuration, name: name, allow: allow, remove: remove).mapError { refusal in
                let said = message(refusal, names: configuration.secrets.map(\.name))
                return CommandFailure(said.text, exitCode: said.exitCode)
            }
        }) {
        case .failure(let failure):
            CommandContext.writeStderr(failure.message)
            return failure.exitCode
        case .success(let value): planned = value
        }
        guard planned.changes else {
            CommandContext.writeStdout(unchangedText(planned))
            return 0
        }
        if let refusal = KeyOwnerGate.refusal(owner.gate, command: command) {
            CommandContext.writeStderr(refusal)
            return OwnerConfirmation.refusalExitCode
        }
        CommandContext.writeStdout(diffText(planned))
        guard case .approved(let authorization) = await owner.approve(question: "  Save? ⏎ ", summary: ownerSummary(planned))
        else {
            CommandContext.writeStdout(KeyOwnerGate.nothingChanged)
            return OwnerConfirmation.refusalExitCode
        }
        // Read again: secrets.json may have changed while the owner was asked.
        let fresh: Plan
        switch load(secrets).flatMap({
            plan($0, name: name, allow: allow, remove: remove).mapError { CommandFailure(message($0, names: []).text) }
        }) {
        case .failure(let failure):
            CommandContext.writeStderr(failure.message)
            return failure.exitCode
        case .success(let value): fresh = value
        }
        guard fresh.before == planned.before else {
            CommandContext.writeStderr("rv secrets edit: \(DisplayedText.field(name))'s rules changed while you were asked; nothing was saved. Run it again.\n")
            return 1
        }
        let written = ConfigChangeAudit.$authorization.withValue(authorization) {
            fresh.updated.write(configDirectory: secrets.configDirectory)
        }
        if case .failure(let error) = written {
            let failure = SecretsRun.failure(error)
            CommandContext.writeStderr("rv secrets edit: \(failure.message)\n")
            return failure.exitCode
        }
        guard let saved = fresh.updated.secret(named: name) else { return 1 }
        CommandContext.writeStdout(savedText(saved))
        return 0
    }

    private static func load(_ secrets: SecretsEnvironment) -> Result<SecretsConfiguration, CommandFailure> {
        SecretsRun.configuration(secrets).mapError { CommandFailure("rv secrets edit: \($0.message)\n", exitCode: $0.exitCode) }
    }

    /// `rv secrets set NAME --allow …` on a key rv already keeps, other than
    /// a re-run of the command that defined it: point at `edit` before any
    /// value is read. Nil lets `set` go on.
    static func setRedirect(
        name: String, allow: [String], configuration: SecretsConfiguration, definition: SecretsRun.Definition?,
        agents: [String], description: String?
    ) -> String? {
        guard allow.isEmpty == false, let existing = configuration.secret(named: name) else { return nil }
        if let definition,
            SecretsRun.rebuilds(existing, from: definition, agents: agents, description: description, in: configuration)
        {
            return nil
        }
        let rules = allow.map { "--allow \(quoted($0))" }.joined(separator: " ")
        return "rv secrets set: \(DisplayedText.field(name)) is already defined. Change its rules with:\n"
            + "\(CommandVocabulary.Glyph.next.rawValue) \(CommandVocabulary.Command.secrets.invocation) edit \(DisplayedText.field(name)) \(rules)\n"
    }

    /// `"POST /graphql"` as v6 writes it; anything a shell reads inside
    /// double quotes is single-quoted instead.
    static func quoted(_ rule: String) -> String {
        if rule.contains(where: { "\"$`\\!".contains($0) }) == false, DisplayedText.field(rule) == rule {
            return "\"\(rule)\""
        }
        return ShellWord.quote(DisplayedText.field(rule))
    }
}

struct SecretsEdit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "edit",
        abstract: "Change a key's allow rules, as the owner, with the change shown first.",
        discussion: """
            --allow adds a rule; --remove-allow takes one away. Only you can run it, in your own
            terminal, and it asks for Touch ID or your password before saving:
              rv secrets edit GITHUB_TOKEN --allow "POST /graphql"
              rv secrets edit GITHUB_TOKEN --remove-allow "POST /graphql"
            New runs use the new rules; agents already running keep theirs until they restart.
            """
    )

    @Argument(help: "The key's name.") var name: String
    @Option(
        name: .customLong("allow"),
        help: "Add a rule: a preset (read-only, github-clone, github-read) or \"METHODS PATH\" (repeatable).")
    var allow: [String] = []
    @Option(name: .customLong("remove-allow"), help: "Take a rule away, written as it is listed (repeatable).")
    var removeAllow: [String] = []

    func validate() throws {
        if allow.isEmpty, removeAllow.isEmpty { throw ValidationError("pass --allow RULE or --remove-allow RULE") }
        if case .failure(let failure) = SecretsRun.allowances(allow) { throw ValidationError(failure.message) }
        if case .failure(let failure) = SecretsRun.allowances(removeAllow) {
            throw ValidationError(failure.message.replacingOccurrences(of: "--allow", with: "--remove-allow"))
        }
    }

    func run() async throws {
        let home = try CommandContext.requireHome(command: "secrets edit")
        let code = await SecretsEditRun.run(
            name: name, allow: try SecretsRun.allowances(allow).get(), remove: try SecretsRun.allowances(removeAllow).get(),
            secrets: .live(home: home), owner: .live(environment: CLIProcess.environment()))
        if code != 0 { throw ExitCode(code) }
    }
}
