import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy

/// Stable codes for `rv secrets` failures under `--json`, so a script can
/// tell "not defined" from "secrets.json unreadable" without parsing text.
/// The raw values are the contract: never rename one.
enum SecretsErrorCode: String, Encodable, Equatable {
    /// No key by that name in secrets.json.
    case notDefined
    /// `get`, `show`, `export`: rv never prints a value.
    case neverShown
    /// secrets.json (or organization policy) could not be read.
    case configUnreadable
    /// `scan`: a path that is not there.
    case pathNotFound
    /// `scan`: a path that is there but is neither a regular file nor a folder, or cannot be read.
    case notScannable
}

/// `{"secrets":[],"error":{"code":"notDefined","name":"STRIPE_KEY","next":"rv secrets add STRIPE_KEY"}}`:
/// the success shape's list, empty, beside the error.
struct SecretsErrorEnvelope: Encodable {
    struct Detail: Encodable, Equatable, Error {
        var code: SecretsErrorCode
        var name: String? = nil
        var path: String? = nil
        var message: String
        var next: String? = nil
    }

    var listKey: String
    var error: Detail

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode([String](), forKey: Key(listKey))
        try container.encode(error, forKey: Key("error"))
    }
}

enum SecretsJSONError {
    /// Under `--json` the envelope on stdout; otherwise `rv <command>: message` on stderr, as before.
    static func fail(
        _ ctx: CommandContext, command: String, listKey: String, _ detail: SecretsErrorEnvelope.Detail,
        exitCode: Int32 = 1
    ) throws -> Never {
        if ctx.explicitRobot {
            try ctx.emit(
                stdout: try RobotJSON.encode(SecretsErrorEnvelope(listKey: listKey, error: detail), options: .pretty),
                exitCode: exitCode)
        }
        try ctx.fail("rv \(command): \(detail.message)\n", exitCode: exitCode)
    }

    /// secrets.json, or the `configUnreadable` error (`--json`) / the usual line.
    static func configuration(
        _ ctx: CommandContext, command: String, listKey: String, _ environment: SecretsEnvironment,
        exitCode: Int32 = 1
    ) throws -> SecretsConfiguration {
        switch SecretsRun.configuration(environment) {
        case .success(let loaded): return loaded
        case .failure(let failure):
            try fail(
                ctx, command: command, listKey: listKey, .init(code: .configUnreadable, message: failure.message),
                exitCode: exitCode)
        }
    }

    /// `rv secrets check NAME --json` for a name secrets.json does not
    /// define: v6's "errors are data" envelope, exit 1 as before. Text
    /// output is the line it always was.
    static func checkPreflight(_ ctx: CommandContext, names: [String], environment: SecretsEnvironment) throws {
        let configuration = try configuration(ctx, command: "secrets check", listKey: "secrets", environment)
        if let undefined = undefined(names, in: configuration) {
            try fail(ctx, command: "secrets check", listKey: "secrets", undefined)
        }
    }

    /// The first name secrets.json does not define, as the `notDefined` error.
    static func undefined(_ names: [String], in configuration: SecretsConfiguration) -> SecretsErrorEnvelope.Detail? {
        guard let name = names.first(where: { configuration.secret(named: $0) == nil }) else { return nil }
        return SecretsErrorEnvelope.Detail(
            code: .notDefined, name: name, message: "\(DisplayedText.field(name)) is not defined in secrets.json",
            next: "\(CommandVocabulary.Alias.secretsAdd.invocation) \(DisplayedText.field(name))")
    }
}

/// `rv secrets get|show|export NAME` (v6 "a kind no"): rv never prints a
/// value. It says so, shows the key's fingerprint and where the value
/// lives, and points at the command that uses it. On stderr with exit 1,
/// so `$(rv secrets get X)` captures nothing and a script stops.
enum SecretsKindNo {
    static let line = "\(CommandVocabulary.Glyph.rv.rawValue) rv rv never shows a value. That's the point."

    struct Shown: Encodable, Equatable {
        var name: String
        var source: String
        var fingerprint: String?
    }

    struct Report: Encodable, Equatable {
        var secrets: [Shown]
        var error: SecretsErrorEnvelope.Detail
    }

    /// Where the value lives, in words: `in your Keychain`, `in 1Password`.
    static func place(_ source: SecretSource) -> String {
        switch source.kind {
        case .keychain: "in " + SecretKeychain.storeName.replacingOccurrences(of: "the ", with: "your ")
        case .hostEnvironment: "in your environment"
        case .onePassword: "in 1Password"
        case .vault: "in Vault"
        case .awsSecretsManager: "in AWS Secrets Manager"
        case .infisical: "in Infisical"
        case .bitwarden: "in Bitwarden"
        case .gcp: "in Google Secret Manager"
        case .azure: "in Azure Key Vault"
        case .awsProfile: "in an AWS profile"
        case .oauth: "minted by rv from an OAuth grant"
        }
    }

    static func report(_ row: SecretsRun.CheckRow?, secret: SecretDefinition?) -> Report {
        let next = secret.map(next) ?? "\(CommandVocabulary.Command.secrets.invocation) describe"
        return Report(
            secrets: secret.map {
                [Shown(name: $0.name, source: $0.source.kind.rawValue, fingerprint: row?.ok == true ? row?.fingerprint : nil)]
            } ?? [],
            error: SecretsErrorEnvelope.Detail(
                code: .neverShown, name: secret?.name, message: "rv never shows a value", next: next))
    }

    static func next(_ secret: SecretDefinition) -> String {
        SecretsRun.runsWithRVRun(secret)
            ? "rv run --secret \(DisplayedText.field(secret.name)) -- <command>"
            : "\(CommandVocabulary.Command.secrets.invocation) describe"
    }

    static func text(_ row: SecretsRun.CheckRow?, secret: SecretDefinition?) -> String {
        var lines = [line]
        if let secret {
            let name = DisplayedText.field(secret.name)
            if let row, row.ok {
                let fingerprint = row.fingerprint.map { " · fingerprint \($0.prefix(8))" } ?? ""
                lines.append("  \(CommandVocabulary.Glyph.done.rawValue) \(name) is \(place(secret.source))\(fingerprint)")
            } else {
                lines.append(
                    "  \(CommandVocabulary.Glyph.watched.rawValue) \(name) is defined, but rv cannot read it now: "
                        + (row?.error ?? "unresolved"))
            }
        }
        lines.append("\(CommandVocabulary.Glyph.next.rawValue) \(report(row, secret: secret).error.next ?? "")")
        return lines.joined(separator: "\n") + "\n"
    }

    static func run(_ verb: String, name: String?, format: FormatFlags) throws -> Never {
        let command = "secrets \(verb)"
        let ctx = CommandContext.current(command: command, format: format)
        let environment = SecretsEnvironment.live(home: try ctx.requireHome())
        let configuration = try SecretsJSONError.configuration(ctx, command: command, listKey: "secrets", environment)
        guard let name else {
            let text = Self.text(nil, secret: nil)
            if ctx.explicitRobot { try ctx.emit(stdout: try RobotJSON.encode(report(nil, secret: nil), options: .pretty), exitCode: 1) }
            try ctx.emit(stdout: "", stderr: text, exitCode: 1)
        }
        guard let secret = configuration.secret(named: name) else {
            if ctx.explicitRobot, let undefined = SecretsJSONError.undefined([name], in: configuration) {
                try SecretsJSONError.fail(ctx, command: command, listKey: "secrets", undefined, exitCode: KeyNames.notFoundExitCode)
            }
            try ctx.emit(
                stdout: "",
                stderr: KeyNames.unknown(name, among: configuration.secrets.map(\.name), list: KeysForgetRun.listCommand),
                exitCode: KeyNames.notFoundExitCode)
        }
        let row = try? SecretsRun.check(configuration, names: [name], environment: environment).get().first
        if ctx.explicitRobot {
            try ctx.emit(stdout: try RobotJSON.encode(report(row, secret: secret), options: .pretty), exitCode: 1)
        }
        try ctx.emit(stdout: "", stderr: text(row, secret: secret), exitCode: 1)
    }
}

/// The three spellings people and agents try. Hidden from help: they only
/// explain, and `rv secrets check` is the command that shows fingerprints.
struct SecretsGet: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get", abstract: "rv never shows a value; says so and shows the fingerprint.", shouldDisplay: false)
    @Argument var name: String?
    @OptionGroup var format: FormatFlags
    func run() throws { try SecretsKindNo.run("get", name: name, format: format) }
}

struct SecretsShow: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show", abstract: "rv never shows a value; says so and shows the fingerprint.", shouldDisplay: false)
    @Argument var name: String?
    @OptionGroup var format: FormatFlags
    func run() throws { try SecretsKindNo.run("show", name: name, format: format) }
}

struct SecretsExport: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export", abstract: "rv never shows a value; says so and shows the fingerprint.", shouldDisplay: false)
    @Argument var name: String?
    @OptionGroup var format: FormatFlags
    func run() throws { try SecretsKindNo.run("export", name: name, format: format) }
}
