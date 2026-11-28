import Foundation
import RVDomain
import RVEngine
import RVPolicy

/// One rule `rv rule suggest` offers: what it is, the week's evidence, and
/// the one command that applies it. A suggestion never applies itself;
/// its command goes through the path rv already has for that change
/// (`rv rule` for a stricter rule, `rv allowlist add-command`, which is the
/// owner's at a terminal and an agent's proposal, for an exact allow).
package enum RuleSuggestion: Sendable, Equatable {
    /// Let exactly this command through: the owner already let it through
    /// `ownerAllowed` times this week in `folder`.
    case allowExactly(Allow)
    /// Say never to what watch mode let run: guarding would have stopped
    /// it `wouldStop` times.
    case never(Never)

    package struct Allow: Sendable, Equatable {
        package var command: String
        package var folder: String
        package var ownerAllowed: Int
        package var stopped: Int
    }

    package struct Never: Sendable, Equatable {
        /// The sentence `rv rule` compiles, as the owner would say it.
        package var sentence: String
        /// What the compiled rule covers (`RuleExamples.covers`).
        package var covers: String
        package var command: String
        package var folder: String
        package var wouldStop: Int
        package var hosts: [String]
    }
}

/// Pure: a week's tally in, at most `limit` suggestions out. The rules:
///
/// - A loosen comes only from the owner: an exact command the owner let
///   through `ownerAllowedThreshold` times or more in one folder. Stops,
///   would-stops and retries are an agent's doing and never count for one.
/// - A loosen is the exact command seen, never a pattern, a rule id or a
///   wider command.
/// - A loosen is never offered for anything `LoosenFloor` holds (the
///   catastrophic floor, rv's own files and self-protection, secret paths,
///   commands rv cannot see into, anything the guard calls weakening),
///   however much evidence there is.
/// - A stricter rule comes from watch mode: a command guarding would have
///   stopped `wouldStopThreshold` times or more, when `rv rule`'s own
///   grammar has a sentence whose rule covers that command.
package enum RuleSuggestions {
    package static let ownerAllowedThreshold = 3
    package static let wouldStopThreshold = 2
    package static let defaultLimit = 3

    /// `existing` are the live rules already saved: a stricter rule they
    /// already make is not offered again.
    package static func suggest(
        from tally: WeekTally, existing: [PolicyPredicate] = [], limit: Int = defaultLimit
    ) -> [RuleSuggestion] {
        let loosens = tally.commands
            .filter { $0.value.ownerAllowed >= ownerAllowedThreshold && $0.value.readsAsLogged }
            .filter { LoosenFloor.permits(command: $0.key.command, rules: $0.value.rules) }
            .sorted { ($0.value.ownerAllowed, $1.key) > ($1.value.ownerAllowed, $0.key) }
            .map { entry in
                RuleSuggestion.allowExactly(.init(
                    command: entry.key.command, folder: entry.key.folder,
                    ownerAllowed: entry.value.ownerAllowed, stopped: entry.value.stopped))
            }
        var seen = Set(existing.map(PredicateKey.init))
        var nevers: [RuleSuggestion] = []
        let watched = tally.commands
            .filter { $0.value.wouldStop >= wouldStopThreshold }
            .sorted { ($0.value.wouldStop, $1.key) > ($1.value.wouldStop, $0.key) }
        for entry in watched {
            guard let rule = NeverSentence.covering(entry.key.command) else { continue }
            guard seen.insert(PredicateKey(rule.predicate)).inserted else { continue }
            nevers.append(.never(.init(
                sentence: rule.sentence, covers: RuleExamples.covers(rule.predicate),
                command: entry.key.command, folder: entry.key.folder,
                wouldStop: entry.value.wouldStop, hosts: entry.value.hosts.sorted())))
        }
        // Loosens first: they are what the owner keeps doing by hand.
        return Array((loosens + nevers).prefix(max(0, limit)))
    }

    /// `PolicyPredicate` is not Hashable; its encoding is.
    struct PredicateKey: Hashable {
        let text: String
        init(_ predicate: PolicyPredicate) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            text = (try? encoder.encode(predicate)).map { String(decoding: $0, as: UTF8.self) } ?? "\(predicate)"
        }
    }
}

/// What a loosen suggestion may never touch, decided from the command
/// text and every rule that stopped it, would have, or was let through.
/// Fails closed: an unreadable rule id, or a command rv would have to
/// guess about, holds.
package enum LoosenFloor {
    package static func permits(command: String, rules: Set<String>) -> Bool {
        guard rules.isEmpty == false else { return false }
        guard rules.allSatisfy(permits(rule:)) else { return false }
        return permits(command: command)
    }

    /// Rule ids never loosened from a suggestion.
    package static func permits(rule raw: String) -> Bool {
        guard let rule = RuleID(rawValue: raw) else { return false }
        if heldPacks.contains(rule.pack.rawValue) { return false }
        if heldPackPrefixes.contains(where: { rule.pack.rawValue.hasPrefix($0) }) { return false }
        if ObserveFloor.ruleIDs.contains(rule) { return false }
        if ObserveCatastrophe.diskRules.contains(rule) || ObserveCatastrophe.rootDeleteRules.contains(rule)
            || rule == ObserveCatastrophe.forkBomb {
            return false
        }
        // A root or home delete under any other name stays held too.
        if rule.pack == .coreFilesystem, rule.pattern.contains("root") || rule.pattern.contains("home") {
            return false
        }
        return true
    }

    /// Packs whose stops a suggestion never loosens: secret paths and rv's
    /// own config (`core.secrets`), MCP host configs (`core.mcp`), disks
    /// (`system.disk`), the judge's reading (`core.judge`), and rv's own
    /// verdicts (`rv.*`: self-protection and every unfinished evaluation,
    /// `observe.floor`: commands rv cannot see into).
    static let heldPacks: Set<String> = [
        PackID.coreSecrets.rawValue, PackID.coreMCP.rawValue, PackID.systemDisk.rawValue,
        PackID.coreJudge.rawValue, "observe.floor",
    ]

    /// `rv.*` (self-protection, indeterminate, timeouts), `pin.*` (a
    /// pinned rule the gate never lets an allowlist entry override) and
    /// `typed.*` (the owner's own sentence: forget it with `rv rule`, do
    /// not route around it).
    static let heldPackPrefixes = ["rv", "pin.", "typed."]

    /// The command is one plain, visible command line: nothing a shell
    /// expands or feeds to another program, nothing redacted or cut, and
    /// nothing that reaches rv, its install, rvd or a secret path.
    package static func permits(command: String) -> Bool {
        guard command.isEmpty == false, command.utf8.count <= 256 else { return false }
        guard command.hasSuffix("…") == false, command.contains("[redacted]") == false else { return false }
        guard command.unicodeScalars.allSatisfy(isPlain) else { return false }
        guard command.contains(where: { shellMeta.contains($0) }) == false else { return false }
        let words = command.split(separator: " ").map(String.init)
        guard let head = words.first, opaqueHeads.contains(head) == false else { return false }
        if words.contains(where: { opaqueHeads.contains($0) && $0 != head }) { return false }
        let shell = ShellCommand(rawValue: command)
        if SelfProtectionGuard.weakensPolicy(shell) { return false }
        if RVDStopGuard.stopsRVD(command) { return false }
        if RVInstallPathGuard.touchesInstall(shell, home: nil, cwd: nil) { return false }
        if words.contains(where: touchesHeldPath) { return false }
        return true
    }

    /// Printable ASCII only: a command a person reads is the command run.
    private static func isPlain(_ scalar: Unicode.Scalar) -> Bool {
        (0x20...0x7E).contains(scalar.value)
    }

    /// Anything a shell expands, chains, redirects or quotes, and `!` for
    /// history: a suggestion is a command a person pastes as it reads.
    private static let shellMeta: Set<Character> = [
        "|", "&", ";", "<", ">", "(", ")", "{", "}", "$", "`", "\\", "\"", "'", "*", "?", "[", "]", "!", "#", "=",
    ]

    /// Programs that run text rv cannot see into, or run another program.
    private static let opaqueHeads: Set<String> = [
        "sh", "bash", "zsh", "dash", "fish", "ksh", "eval", "source", ".", "exec", "env", "sudo", "doas", "xargs",
        "python", "python3", "node", "perl", "ruby", "php", "osascript", "nohup", "time", "command", "builtin",
        "curl", "wget", "rv", "rvd",
    ]

    /// rv's own files, wiring and secrets, by any word that names them.
    private static func touchesHeldPath(_ word: String) -> Bool {
        if SecretPathCatalog.dayOne.firstMatch(of: word) != nil { return true }
        let lowered = word.lowercased()
        return heldPathFragments.contains { lowered.contains($0) }
    }

    private static let heldPathFragments = [
        ".config/rv", ".rv/", "/rv/", "dev.rv.", "rvd", ".env", ".ssh", ".aws", ".gnupg", ".netrc", "secret",
        "token", "credential", "password", "id_rsa", "id_ed25519", ".pem", ".key", "keychain", "launchagents",
        ".claude", ".codex", "settings.json", "hooks",
    ]
}

/// The `rv rule` sentences a stricter suggestion may use: each is
/// compiled by `rv rule`'s own grammar, and offered only when the rule it
/// compiles to covers the command (through rv's own analyzer, as
/// `RuleProof` tests a rule). Most specific first.
package enum NeverSentence {
    package struct Rule: Sendable, Equatable {
        package var sentence: String
        package var predicate: PolicyPredicate
    }

    static let sentences = [
        "never force-push to main",
        "never force-push to master",
        "never force-push",
        "never git reset --hard",
        "never git clean",
        "never git restore",
    ]

    package static func covering(_ command: String) -> Rule? {
        guard command.isEmpty == false else { return nil }
        let session = EvaluateSession(snapshots: [], enabledPacks: [])
        let analysis = session.evaluateWithSemantics(
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: [])
        ).analysis.innermost
        let compiler = PlainEnglishRuleCompiler()
        for sentence in sentences {
            guard case .rule(let preview) = compiler.draft(sentence), preview.rule.verdict == .deny,
                  preview.allowedToSave
            else { continue }
            let predicate = preview.rule.predicate
            let covers: Bool = switch analysis {
            case .git(let git): PolicyMatch.matches(predicate, action: git)
            case .filesystem(let filesystem): PolicyMatch.matches(predicate, action: filesystem)
            case .wrapper, .unwrapLimited, .unknown: false
            }
            if covers { return Rule(sentence: sentence, predicate: predicate) }
        }
        return nil
    }
}
