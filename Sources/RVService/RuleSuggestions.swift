import Foundation
import RVDomain
import RVEngine
import RVPacks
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

        package init(command: String, folder: String, ownerAllowed: Int, stopped: Int) {
            self.command = command
            self.folder = folder
            self.ownerAllowed = ownerAllowed
            self.stopped = stopped
        }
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
    ///
    /// `verdict` is rv's own reading of a command now (`CommandReading`): the
    /// log is a same-user file, so the rule ids in it are only a claim. With
    /// no verdict (the packs did not load), no allow is suggested. A command
    /// whose matching view is in `allowlisted` is already let through and is
    /// not suggested again.
    package static func suggest(
        from tally: SuggestionEvidence, existing: [PolicyPredicate] = [], allowlisted: Set<String> = [],
        covered: (SuggestionEvidence.Key) -> Bool = { _ in false },
        verdict: CommandReading?, home: HomeDirectory? = nil, limit: Int = defaultLimit
    ) -> [RuleSuggestion] {
        let loosens = tally.commands
            .filter { $0.value.ownerAllowed >= ownerAllowedThreshold && $0.value.readsAsLogged }
            // The allow is limited to the evidence's folder, so it must be
            // one a person can read and paste: plain path characters only.
            .filter { LoosenFloor.isPlainFolder($0.key.folder) }
            .filter { allowlisted.contains(EvaluationWorld.matchingView(of: ShellCommand(rawValue: $0.key.command)).rawValue) == false }
            .filter { covered($0.key) == false }
            .filter { entry in
                guard let verdict else { return false }
                return LoosenFloor.permits(command: entry.key.command, rules: entry.value.rules, verdict: verdict, home: home)
            }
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
    /// The logged rules, the text, and rv's own reading now must all
    /// agree. rv's reading decides: it must be a deny, by a rule that is
    /// not held, not pinned, not catastrophic, and one of the rules the log
    /// names (so a forged row cannot borrow an ordinary rule's id for a
    /// command rv stops under another).
    package static func permits(
        command: String, rules: Set<String>, verdict: CommandReading, home: HomeDirectory?
    ) -> Bool {
        guard rules.isEmpty == false else { return false }
        guard rules.allSatisfy(permits(rule:)) else { return false }
        guard permits(command: command) else { return false }
        let result = verdict.evaluate(command)
        guard case .deny(let deny) = result.decision else { return false }
        guard permits(rule: deny.ruleID.rawValue), rules.contains(deny.ruleID.rawValue) else { return false }
        if ObserveCatastrophe.isCatastrophic(result, command: command, home: home) { return false }
        // Permissions on anything outside home (`chmod -R 777 /usr/local`):
        // the log shows home as `~`, so an absolute word is outside it.
        if deny.ruleID.pack.rawValue == "system.permissions",
           command.split(separator: " ").contains(where: { $0.hasPrefix("/") }) {
            return false
        }
        if HookAuthorization.isPinned(result) { return false }
        return true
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
        // A root or home rule under any pack's name stays held too.
        if rule.pattern.contains("root") || rule.pattern.contains("home") {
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
        // A leading dash would read as an option of `rv allowlist add-command`.
        guard let head = words.first, head.hasPrefix("-") == false, opaqueHeads.contains(head) == false else {
            return false
        }
        // A system root, the home directory or a device as a target holds,
        // whatever rule stopped it (`chmod -R 777 ~`, `chown -R x /`).
        if words.contains(where: namesRootOrHome) { return false }
        if words.contains(where: { opaqueHeads.contains($0) && $0 != head }) { return false }
        if HistoryGit.destroys(command, words: words) { return false }
        let shell = ShellCommand(rawValue: command)
        if SelfProtectionGuard.weakensPolicy(shell) { return false }
        if RVDStopGuard.stopsRVD(command) { return false }
        if RVInstallPathGuard.touchesInstall(shell, home: nil, cwd: nil) { return false }
        if words.contains(where: touchesHeldPath) { return false }
        return true
    }

    private static func namesRootOrHome(_ word: String) -> Bool {
        if word.hasPrefix("/dev/") { return true }
        if ["~", "~/", "/", "$HOME", "~root"].contains(word) { return true }
        var trimmed = word
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        if ObserveCatastrophe.systemRoots.contains(trimmed) { return true }
        // A top-level folder of home (`~/Library`, `~/.config`) is as wide.
        if trimmed.hasPrefix("~/"), trimmed.dropFirst(2).contains("/") == false { return true }
        return false
    }

    /// `~/…` or `/…`, in letters, digits, `/ . _ - ~` and space, never `/` or `~` alone.
    package static func isPlainFolder(_ folder: String) -> Bool {
        guard folder.hasPrefix("/") || folder.hasPrefix("~/"), folder != "/", folder.count > 2 else { return false }
        guard folder.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }) else { return false }
        guard PolicyLoosen.heldWorkspaces.contains(folder) == false else { return false }
        return folder.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "/._-~ ".unicodeScalars.contains(scalar))
        }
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

/// The git commands that destroy history or unsaved work, held from an
/// allow suggestion whatever rule stopped them (Chris, 2026-11-28):
/// `git reset --hard`; a force push of any kind (`--force`, `-f`,
/// `--force-with-lease`, a `+refspec`) to main or master, or to a branch
/// the line does not name; a forced `git clean`; `git branch -D` of main or
/// master; a push that deletes main or master; any `--mirror` push;
/// `git stash clear`; and discarding work tree changes (`git checkout --
/// .`, `git restore`). `git` by any path counts. Read through rv's own analyzer, as `RuleProof` does,
/// with the words as a second look.
package enum HistoryGit {
    static let protectedBranches: Set<String> = ["main", "master"]

    package static func destroys(_ command: String, words: [String]) -> Bool {
        // `git` by any path (`/usr/bin/git`, `/opt/homebrew/bin/git`) or
        // behind a launcher (`xcrun git`): the word's last path component.
        let namesGit = words.contains(where: isGit)
        let session = EvaluateSession(snapshots: [], enabledPacks: [])
        let analysis = session.evaluateWithSemantics(
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: [])
        ).analysis.innermost
        guard case .git(let git) = analysis else {
            // A git line the analyzer cannot read is held rather than guessed.
            return namesGit
        }
        if words.contains(where: { $0.hasPrefix("+") || $0.contains(":+") }) { return true }
        if branchDeletesProtected(words) { return true }
        if subcommand("stash", in: words).map({ $0.first == "clear" }) == true { return true }
        let held: [PolicyPredicate] = [
            .gitReset(mode: .hard), .gitDiscardWorktree(pathspec: nil), .gitClean(force: true, directories: nil),
        ]
        if held.contains(where: { PolicyMatch.matches($0, action: git) }) { return true }
        guard let push = subcommand("push", in: words) else { return false }
        // A mirror push rewrites and deletes every ref on the remote.
        if push.contains("--mirror") { return true }
        let positional = push.filter { $0.hasPrefix("-") == false }
        // A push that deletes main or master: `origin :main`, `--delete main`, `-d main`.
        if positional.contains(where: { $0.hasPrefix(":") && namesProtected(String($0.dropFirst())) }) { return true }
        if push.contains(where: { $0 == "--delete" || $0 == "-d" }), positional.contains(where: namesProtected) { return true }
        let forced = PolicyMatch.matches(.gitPush(force: .exactly(.force), branch: nil), action: git)
            || PolicyMatch.matches(.gitPush(force: .exactly(.forceWithLease), branch: nil), action: git)
            || push.contains(where: { $0 == "-f" || $0.hasPrefix("--force") })
        if forced {
            // `git push -f` alone pushes the current branch, which may be main.
            if positional.count < 2 { return true }
            if positional.contains(where: namesProtected) { return true }
        }
        return false
    }

    static func isGit(_ word: String) -> Bool {
        (word as NSString).lastPathComponent == "git"
    }

    /// The words after `name` when it follows a `git` word, else nil.
    private static func subcommand(_ name: String, in words: [String]) -> ArraySlice<String>? {
        guard let git = words.firstIndex(where: isGit),
              let index = words[(git + 1)...].firstIndex(of: name)
        else { return nil }
        return words[(index + 1)...]
    }

    private static func namesProtected(_ word: String) -> Bool {
        word.split(separator: ":").contains { part in
            let name = part.hasPrefix("refs/heads/") ? String(part.dropFirst(11)) : String(part)
            return protectedBranches.contains(name)
        }
    }

    private static func branchDeletesProtected(_ words: [String]) -> Bool {
        guard let rest = subcommand("branch", in: words) else { return false }
        let forcedDelete = rest.contains("-D") || rest.contains("-Df") || rest.contains("-fD")
            || (rest.contains(where: { $0 == "-d" || $0 == "--delete" }) && rest.contains(where: { $0 == "-f" || $0 == "--force" }))
        return forcedDelete && rest.contains(where: namesProtected)
    }
}

/// rv's own reading of a command now, with every pack enabled: what a
/// loosen suggestion is checked against instead of the rule ids the log
/// claims. A value around a function so tests can read with a fixed pack
/// set.
package struct CommandReading: Sendable {
    package let evaluate: @Sendable (String) -> EvaluationResult

    package init(evaluate: @escaping @Sendable (String) -> EvaluationResult) {
        self.evaluate = evaluate
    }

    /// Every pack rv ships, enabled. Nil when they cannot be loaded.
    package static func allPacks() -> CommandReading? {
        guard let snapshots = try? PackRegistry.loadAll(), snapshots.isEmpty == false else { return nil }
        let ids = snapshots.map(\.id)
        let session = EvaluateSession(snapshots: snapshots, enabledPacks: ids)
        return CommandReading { command in
            session.evaluateWithSemantics(EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: ids))
        }
    }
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
