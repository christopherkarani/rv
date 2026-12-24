import RVDomain
import Foundation

// MARK: - The stop card (one plain stop, no asks)
//
// Every stop rv sends reads the same on every surface, like other command guards:
//
//     ✕ rv stopped this · throws away changes you haven't committed
//       git reset --hard origin/main
//
//       Safer  git stash
//              sets them aside; git stash pop brings them back
//       You    meant it? run it yourself, in your terminal
//
// The agent reads the same card, with the safer command on one line, and
// one sentence after it: don't retry or reword it, run the safer command,
// or tell the owner.
//
//     ✕ rv stopped this · throws away changes you haven't committed
//       git reset --hard origin/main
//       Safer  git stash  (sets them aside; git stash pop brings them back)
//     Don't retry it or reword it. Run the safer command, or tell Chris
//     what you needed. Only Chris can run the original, in their own terminal.
//
// There is no ask, no unlock code and no `--always` in the free product:
// a person who meant it runs it in their own terminal. Claude Code and
// Cursor show each voice to its reader; every other host shows the
// agent's text to both (`StopCard.sharedText`). The headline says the harm
// in plain words (pack `harm`, or a fact rv reads off the command itself);
// the rule id never shows on a stop, only on `rv why`. Facts come only from
// the command rv already holds, redacted: never a network call, never a
// disk read.

/// What the person may do about one stop.
public enum StopCardStep: Sendable, Equatable {
    /// They run it themselves, in their own terminal.
    case runYourself
    /// One rv repair command the owner runs (`rv doctor`).
    case ownerRuns(String)
    /// The rule's own words for the person and the agent ("meant it? git
    /// fetch, check, then push it yourself").
    case pinned(personLine: String, agentLine: String)
    /// Nothing anyone should do (`rm -rf ~`). `provedAtInstall`: rv's
    /// setup proved this exact stop.
    case nothingToDo(provedAtInstall: Bool)
}

/// One stop, in both voices.
public struct StopCard: Sendable, Equatable {
    /// The verdict word after the glyph.
    public var verdict: String
    /// The harm in plain words, or the rule's why.
    public var headline: String
    /// Whether `headline` is a harm (`it <harm>` reads as a sentence).
    public var headlineIsHarm: Bool
    /// The command (redacted first line) or the file path, or nil.
    public var subject: String?
    /// One fact rv read off the command, or nil.
    public var fact: String?
    /// A command the agent may run now, vetted to pass rv, or nil.
    public var safer: String?
    /// What the safer command does instead, or nil.
    public var saferNote: String?
    /// What the agent does after the safer command, or nil.
    public var agentFollowUp: String?
    /// The agent's "don't retry" sentence.
    public var dontRetry: String
    /// An agent hint when nothing should be run ("name a folder in the
    /// project"), or nil.
    public var agentHint: String?
    /// The person's step.
    public var step: StopCardStep
    /// How far the rule may be taken past rv.
    public var reach: StopReach
    /// The rule that stopped it (for logs and `rv why`, never shown here).
    public var rule: RuleID
    /// The third-try note, or nil.
    public var again: String?
    public var owner: OwnerName

    /// `✕ rv stopped this · <harm>`.
    public var headlineLine: String {
        "\(CommandVocabulary.Glyph.stopped.rawValue) \(verdict) · \(headline)"
    }

    /// The head of the card: headline, command, fact.
    var headLines: [String] {
        var lines = [headlineLine]
        if let subject, subject.isEmpty == false { lines.append("  " + subject) }
        if let fact { lines.append("  " + fact) }
        return lines
    }

    /// The person's card.
    public var personText: String {
        var lines = headLines
        lines.append("")
        if let safer {
            lines.append("  " + cardLabel("Safer") + safer)
            if let saferNote { lines.append("  " + cardLabel("") + saferNote) }
        }
        lines.append("  " + cardLabel("You") + youLine)
        return lines.joined(separator: "\n")
    }

    /// The agent's text: the same card, the safer command on one line, and
    /// one sentence.
    public var agentText: String {
        agentLines.joined(separator: "\n")
    }

    /// For a host that shows one text to both: exactly the agent's text,
    /// whose last sentence also tells the person what they can do.
    public var sharedText: String { agentText }

    /// The person's `You` line.
    public var youLine: String {
        switch step {
        case .runYourself:
            return meantItLine
        case .ownerRuns(let command):
            return "\(command)\(commandGap)finds and fixes it"
        case .pinned(let personLine, _):
            return personLine
        case .nothingToDo:
            return "nothing to do"
        }
    }

    var agentLines: [String] {
        var lines = headLines
        if let safer {
            if let agentFollowUp {
                // The note speaks to the person ("Claude saves it"); the
                // agent reads its own next step instead.
                lines.append("  " + cardLabel("Safer") + safer)
                lines.append("  " + cardLabel("") + agentFollowUp)
            } else {
                lines.append("  " + cardLabel("Safer") + safer + (saferNote.map { "\(commandGap)(\($0))" } ?? ""))
            }
        }
        if let again { lines.append("Again: " + again) }
        lines.append(agentSentence)
        return lines
    }

    /// What the agent does next, in one sentence (two at most).
    var agentSentence: String {
        let name = owner.spoken
        switch step {
        case .nothingToDo:
            let hint = agentHint.map { " " + $0 } ?? ""
            return "\(dontRetry)\(hint) Don't ask \(name) to run this."
        case .ownerRuns(let command):
            return "Don't retry it yet. Ask \(name) to run\(commandGap)\(command)."
        case .pinned(_, let agentLine):
            return "\(dontRetry) \(capitalized(agentLine))"
        case .runYourself:
            if safer != nil {
                return "\(dontRetry) Run the safer command, or tell \(name) what you needed. "
                    + "Only \(name) can run the original, in their own terminal."
            }
            return "\(dontRetry) Tell \(name) what you needed. Only \(name) can run it, in their own terminal."
        }
    }
}

/// A budget stop's headline, also the prompt refusal's words.
public let budgetSpentHeadline = "today's budget is spent"

/// What the owner types to raise today's budget.
public let budgetRaiseCommand = "rv usage +10 today"

/// The person's step when they meant it.
public let meantItLine = "meant it? run it yourself, in your terminal"

/// The agent's default "don't retry" sentence.
public let dontRetrySentence = "Don't retry it or reword it."

private func capitalized(_ text: String) -> String {
    guard let first = text.first else { return text }
    return first.uppercased() + text.dropFirst()
}

/// `Safer  `, `You    ` (7 wide, as the card sets it).
func cardLabel(_ label: String) -> String {
    label + String(repeating: " ", count: max(1, 7 - label.count))
}

// MARK: - Composing a card

/// The card for an evaluated deny of `command` (nil for a file tool's
/// stop, which has no command; the caller sets the path as its subject).
public func stopCard(
    command: ShellCommand?,
    deny: Deny,
    voice: StopVoice,
    host: HookHost? = nil
) -> StopCard {
    let advice = voice.advice(deny.ruleID)
    let preview = command.map(hookDenyCommandPreview)
    let facts = StopFacts.read(deny, preview: preview, host: host) ?? StopFacts()
    let reach = StopReach(rule: deny.ruleID)
    let harm = facts.harm ?? advice?.harm.map(singleLine)
    let saferRaw = voice.saferCommand(for: deny, command: command, host: host)
    let safer = saferRaw.map(singleLine).flatMap { $0.isEmpty || namesAWayPast($0) ? nil : $0 }
    let saferNote = safer == nil ? nil : (facts.saferCommand != nil ? facts.saferNote : advice?.saferNote.map(singleLine))
    return StopCard(
        verdict: CommandVocabulary.stopCardVerdict,
        headline: harm ?? stopWhy(deny.reason, command: command),
        headlineIsHarm: harm != nil,
        subject: preview,
        fact: facts.fact,
        safer: safer,
        saferNote: saferNote,
        agentFollowUp: safer == nil ? nil : facts.agentFollowUp.map { $0.replacingOccurrences(of: "OWNER", with: voice.owner.spoken) },
        dontRetry: facts.dontRetry ?? dontRetrySentence,
        agentHint: facts.agentHint,
        step: cardStep(deny: deny, facts: facts, advice: advice, owner: voice.owner),
        reach: reach,
        rule: deny.ruleID,
        again: stopStreakNote(voice.streak),
        owner: voice.owner
    )
}

private func cardStep(deny: Deny, facts: StopFacts, advice: StopAdvice?, owner: OwnerName) -> StopCardStep {
    if let nothing = facts.nothingToDo {
        return .nothingToDo(provedAtInstall: nothing)
    }
    if let step = ownerRepairStep(in: deny.reason) { return .ownerRuns(step) }
    let name = owner.spoken
    let personLine = facts.pinnedPersonLine ?? pinnedPersonLine(advice?.whoActs)
    let agentLine = facts.pinnedAgentLine?.replacingOccurrences(of: "OWNER", with: name)
        ?? pinnedAgentLine(advice?.whoActs, owner: owner)
    guard let personLine, let agentLine else { return .runYourself }
    return .pinned(personLine: personLine, agentLine: agentLine)
}

/// The pack's `who_acts`, which speaks to the person ("you, in your own
/// terminal, after checking no one else pushed"), as the person's line;
/// nil when it adds nothing to `meantItLine`.
private func pinnedPersonLine(_ whoActs: String?) -> String? {
    guard let whoActs, whoActs.trimmingCharacters(in: .whitespaces).isEmpty == false else { return nil }
    let text = singleLine(whoActs)
    let lower = text.lowercased()
    guard lower == "you" || lower.hasPrefix("you,") || lower.hasPrefix("you ") else { return text }
    let rest = String(text.dropFirst(3)).replacingOccurrences(of: "in your own terminal", with: "in your terminal")
    if rest.isEmpty || rest == ", in your terminal" { return nil }
    return "meant it? run it yourself" + rest
}

/// The same, as the agent reads it: only the owner can run it.
private func pinnedAgentLine(_ whoActs: String?, owner: OwnerName) -> String? {
    guard let whoActs, whoActs.trimmingCharacters(in: .whitespaces).isEmpty == false else { return nil }
    let text = singleLine(whoActs)
    let lower = text.lowercased()
    guard lower == "you" || lower.hasPrefix("you,") || lower.hasPrefix("you ") else {
        return "don't ask \(owner.spoken) to run this (\(text))."
    }
    let rest = String(text.dropFirst(3)).replacingOccurrences(of: "your own", with: "their own")
        .replacingOccurrences(of: "your ", with: "their ")
    if rest.isEmpty || rest == ", in their terminal" { return nil }
    return "only \(owner.spoken) can run it" + rest + "."
}

// MARK: - Facts rv reads off the command

/// What a stop can say about its command from the command alone (already
/// redacted): no disk, no network.
struct StopFacts: Sendable, Equatable {
    var harm: String?
    var fact: String?
    var saferCommand: String?
    var saferNote: String?
    var agentFollowUp: String?
    var dontRetry: String?
    var agentHint: String?
    var pinnedPersonLine: String?
    var pinnedAgentLine: String?
    /// Non-nil: nothing to do; true when setup proved this exact stop.
    var nothingToDo: Bool?

    /// Today's budget is spent (`rv usage`). The reason carries the
    /// amounts rvd read: `today's budget is spent · $20.03 of $20 today`.
    /// Only the owner raises it, in their own terminal.
    static func budget(reason: String) -> StopFacts {
        let parts = singleLine(reason).components(separatedBy: " · ")
        let amounts = parts.count > 1 ? parts.dropFirst().joined(separator: " · ") : nil
        return StopFacts(
            harm: budgetSpentHeadline,
            fact: amounts,
            pinnedPersonLine: "raise it yourself, in your terminal: \(budgetRaiseCommand)",
            pinnedAgentLine: "tell OWNER today's budget is spent and where you got to, then stop. Only OWNER can raise it.")
    }

    /// What the reason tells, else what `preview` does.
    static func read(_ deny: Deny, preview: String?, host: HookHost?) -> StopFacts? {
        if BuiltinRule(deny.ruleID) == .budgetSpent { return budget(reason: deny.reason) }
        if let read = UnnamedSecretRead(reason: deny.reason) { return leavingOut(read, of: preview) }
        return preview.flatMap { read(rule: deny.ruleID, preview: $0, host: host) }
    }

    private static func read(rule: RuleID, preview: String, host: HookHost?) -> StopFacts? {
        if let download = DownloadPipe(preview), rule == BuiltinRule.unwrapLimited.ruleID {
            return download.facts(host: host)
        }
        if rule == BuiltinRule.waitingShell.ruleID { return waitingShell }
        if rule.pack == .coreFilesystem, let facts = rmFacts(rule: rule, preview: preview) {
            return facts
        }
        if StopReach(rule: rule) == .rewritesShared, let push = GitPushWords(preview) {
            return push.facts(rule: rule)
        }
        return nil
    }

    /// The agent can do the same work one command at a time.
    private static let waitingShell = StopFacts(
        harm: "opens a shell rv can't check",
        fact: "rv is never asked about what is typed into it",
        dontRetry: "Send each command on its own instead, like  ssh HOST 'ls', so rv can check it.",
        pinnedPersonLine: meantItLine,
        pinnedAgentLine: "only OWNER can open this shell, in their own terminal.")

    private static let rmRules: Set<String> = [
        "rm-rf-root-home", "rm-r-f-separate-root-home", "rm-recursive-force-root-home",
        "rm-rf-general", "rm-r-f-separate", "rm-recursive-force-long",
    ]

    private static func rmFacts(rule: RuleID, preview: String) -> StopFacts? {
        guard rmRules.contains(rule.pattern) else { return nil }
        let words = preview.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let rm = words.firstIndex(where: { $0 == "rm" || $0.hasSuffix("/rm") }) else { return nil }
        let operands = words[(rm + 1)...].prefix { isCommandSeparator($0) == false }
            .filter { $0.hasPrefix("-") == false }
        guard operands.count == 1, let target = operands.first else { return nil }
        if wholeHomeTargets.contains(target) || wholeDiskTargets.contains(target) {
            return StopFacts(
                harm: wholeHomeTargets.contains(target) ? "deletes your home folder" : "deletes everything on this computer",
                fact: "nothing brings it back",
                agentHint: "If you meant a folder in the project, name it, like  rm -rf ./build.",
                nothingToDo: preview == HookProof.command)
        }
        let outside = target.hasPrefix("/") || target.hasPrefix("~") || target.hasPrefix("$HOME")
            || target.hasPrefix("${HOME}") || target.hasPrefix("..")
        guard target.count <= 80, target.contains("[redacted]") == false else { return nil }
        // The pack's safer command is `ls -la PATH`; name the real folder
        // when it is plain enough to paste as it is.
        let plain = target.unicodeScalars.allSatisfy { safeOperand.contains($0) }
        return StopFacts(
            harm: outside ? "deletes a folder outside this project" : nil,
            saferCommand: plain && target.hasPrefix("-") == false ? "ls -la " + target : nil,
            saferNote: plain ? "shows what is in it first" : nil)
    }

    /// Letters a target may hold to be pasted into `ls -la` unquoted.
    private static let safeOperand = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._/~-+@"))

    private static let wholeHomeTargets: Set<String> = [
        "~", "~/", "~/*", "$HOME", "$HOME/", "$HOME/*", "${HOME}", "${HOME}/", "${HOME}/*",
        "\"$HOME\"", "\"${HOME}\"",
    ]
    private static let wholeDiskTargets: Set<String> = ["/", "/*"]
}

private func isCommandSeparator(_ word: String) -> Bool {
    ["|", "||", "&&", ";", "&"].contains(word) || word.hasPrefix("#")
}

/// `curl … URL | sh` or `wget -qO- URL | bash`: a download piped straight
/// into a shell, read off the redacted first line.
struct DownloadPipe: Sendable, Equatable {
    var tool: String
    var url: String
    var shell: String

    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh"]

    init?(_ preview: String) {
        let segments = preview.split(separator: "|", omittingEmptySubsequences: false).map {
            $0.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        }
        guard segments.count == 2, preview.contains("||") == false,
              let fetch = Self.program(segments[0]), fetch.name == "curl" || fetch.name == "wget",
              let run = Self.program(segments[1]), Self.shells.contains(run.name)
        else { return nil }
        let urls = fetch.args.filter { $0.hasPrefix("https://") || $0.hasPrefix("http://") }
        guard urls.count == 1, let url = urls.first, Self.isPlainURL(url) else { return nil }
        self.tool = fetch.name
        self.url = url
        self.shell = run.name
    }

    /// The program's name (path stripped) and its words, past `sudo`.
    private static func program(_ words: [String]) -> (name: String, args: [String])? {
        let rest = words.drop { $0 == "sudo" || $0 == "command" }
        guard let first = rest.first else { return nil }
        let name = first.split(separator: "/").last.map(String.init) ?? first
        return (name, Array(rest.dropFirst()))
    }

    /// Letters, digits and URL punctuation the shell reads as one plain
    /// word: no quotes, globs, variables or redactions.
    private static func isPlainURL(_ url: String) -> Bool {
        guard url.count <= 200, url.contains("[redacted]") == false else { return false }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~:/%+=,@".unicodeScalars)
        return url.unicodeScalars.allSatisfy(allowed.contains)
    }

    var siteName: String {
        let afterScheme = url.split(separator: "/", omittingEmptySubsequences: true).dropFirst().first
        return afterScheme.map(String.init) ?? url
    }

    /// The save-it-first command, for the tool the agent already used.
    var saveCommand: String {
        tool == "wget" ? "wget -O install.sh \(url)" : "curl -fsSL \(url) -o install.sh"
    }

    func facts(host: HookHost?) -> StopFacts {
        StopFacts(
            harm: "runs a script nobody has read",
            fact: "from \(siteName), piped straight into \(shell)",
            saferCommand: saveCommand,
            saferNote: "\(agentName(host)) saves it and tells you what it does",
            agentFollowUp: "then tell OWNER in 3 lines what the script does.",
            pinnedPersonLine: "trust it? read it, then run it yourself",
            pinnedAgentLine: "only OWNER can run it, in their own terminal."
        )
    }
}

/// The agent's name on the person's card.
private func agentName(_ host: HookHost?) -> String {
    switch host {
    case .claude?: "Claude"
    case .codex?: "Codex"
    case .cursor?: "Cursor"
    default: "the agent"
    }
}

/// `git push [options] [remote] [refspec]`, read off the redacted line.
struct GitPushWords: Sendable, Equatable {
    var branch: String?
    var forced: Bool

    init?(_ preview: String) {
        let words = preview.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            .prefix { isCommandSeparator($0) == false }
        guard let git = words.firstIndex(of: "git"), git + 1 < words.endIndex, words[git + 1] == "push" else {
            return nil
        }
        let rest = Array(words[(git + 2)...])
        let options = rest.filter { $0.hasPrefix("-") }
        let positional = rest.filter { $0.hasPrefix("-") == false }
        var forced = options.contains { option in
            option == "--force" || option.hasPrefix("--force-with-lease") || option == "--force-if-includes"
                || option == "--mirror"
                || (option.hasPrefix("--") == false && option.dropFirst().contains("f"))
        }
        var branch: String?
        if positional.count >= 2 {
            var refspec = positional[1]
            if refspec.hasPrefix("+") {
                forced = true
                refspec.removeFirst()
            }
            if let colon = refspec.lastIndex(of: ":") {
                refspec = String(refspec[refspec.index(after: colon)...])
            }
            if refspec.hasPrefix("refs/heads/") { refspec.removeFirst("refs/heads/".count) }
            let plain = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._/".unicodeScalars)
            if refspec.isEmpty == false, refspec != "HEAD", refspec.count <= 60,
               refspec.unicodeScalars.allSatisfy(plain.contains) {
                branch = refspec
            }
        }
        self.branch = branch
        self.forced = forced
    }

    func facts(rule: RuleID) -> StopFacts {
        let named = branch ?? "a shared branch"
        guard forced else {
            return StopFacts(harm: "changes \(named) on the remote")
        }
        let plus = branch.map { "+\($0)" } ?? "a + refspec"
        return StopFacts(
            harm: branch.map { "rewrites \($0) on the remote" } ?? "rewrites history on the remote",
            fact: "commits other people pushed to \(branch ?? "it") would be lost",
            dontRetry: "Don't retry it with --force-with-lease, \(plus) or -f.",
            pinnedPersonLine: "meant it? git fetch, check, then push it yourself",
            pinnedAgentLine: "only OWNER can force-push \(branch ?? "it"), in their own terminal."
        )
    }
}
