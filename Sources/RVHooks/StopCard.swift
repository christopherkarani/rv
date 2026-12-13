import RVDomain
import Foundation

// MARK: - The stop card (launch, two voices)
//
// A rule's stop speaks twice. The person reads a short card:
//
//     ✕ Stopped · throws away changes you haven't committed
//
//       Safer  git stash
//              sets them aside; git stash pop brings them back
//       You    rv unlock 7f3a2c  runs it once; rv keeps a copy first
//
// The agent reads instructions: don't retry a variant, a safe move it can
// run now, and how to ask the owner:
//
//     rv stopped this: it throws away changes you haven't committed.
//     Do now:  git stash  (sets them aside; git stash pop brings them back)
//     If Chris wants it: ask them to run  rv unlock 7f3a2c,
//              then wait with  rv wait 7f3a2c  and run it once.
//
// Claude Code and Cursor show each its own text. Every other host shows
// one text to both, so it gets the agent's text with the person's `You`
// line last (`StopCard.sharedText`). The headline says the harm in plain
// words (pack `harm`, or a fact rv reads off the command itself); the rule
// id moves behind `rv why`. Facts come only from the command rv already
// holds, redacted: never a network call, never a disk read.

/// What the person may do about one stop.
public enum StopCardStep: Sendable, Equatable {
    /// An unlock code: run it once.
    case unlock(AllowOnceUnlockCode)
    /// An earlier code for the same command is still waiting.
    case earlierCode
    /// The ask is waiting in the RV app (macOS).
    case approveInRV
    /// One rv repair command the owner runs (`rv doctor`).
    case ownerRuns(String)
    /// No code was minted for this ask: the owner runs it themselves.
    case runYourself
    /// A pinned stop: no unlock exists. `personLine` is the person's
    /// step ("trust it? run it yourself, in your terminal").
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
    /// The rule that stopped it (`--always` is offered by rule).
    public var rule: RuleID
    /// Whether an unlocked run keeps an undo copy first.
    public var keepsCopy: Bool
    /// The third-try note, or nil.
    public var again: String?
    public var owner: OwnerName

    /// The person's card.
    public var personText: String {
        var lines = [headlineLine]
        if let fact { lines.append("  " + fact) }
        lines.append("")
        if let safer {
            lines.append("  " + cardLabel("Safer") + safer)
            if let saferNote { lines.append("  " + cardLabel("") + saferNote) }
        }
        let you = youLines
        lines.append("  " + cardLabel("You") + you[0])
        for line in you.dropFirst() { lines.append("  " + cardLabel("") + line) }
        return lines.joined(separator: "\n")
    }

    /// `✕ Stopped · <harm>`.
    public var headlineLine: String {
        "\(CommandVocabulary.Glyph.stopped.rawValue) \(verdict) · \(headline)"
    }

    /// The agent's instructions.
    public var agentText: String {
        agentLines.joined(separator: "\n")
    }

    /// For a host that shows one text to both: the card's headline and fact
    /// (so the person reads what happened, and the agent why), the agent's text,
    /// then the person's step last so they still find it.
    public var sharedText: String {
        let you = youLines
        var lines = [headlineLine]
        if let fact { lines.append("  " + fact) }
        lines += agentLines
        lines.append(agentLabel("You:") + you[0])
        for line in you.dropFirst() { lines.append(agentLabel("") + line) }
        return lines.joined(separator: "\n")
    }

    /// The person's `You` lines, first line first.
    public var youLines: [String] {
        let unlock = CommandVocabulary.Alias.unlock.invocation
        switch step {
        case .unlock(let code):
            let once = keepsCopy ? "runs it once; rv keeps a copy first" : "runs it once"
            let first = "\(unlock) \(code.rawValue)\(commandGap)\(once)"
            // `--always` only where `rv unlock CODE --always` saves one
            // (`AlwaysAllowRefusal`, through the same `StopReach`).
            switch AlwaysAllowRefusal.refusal(for: rule) {
            case nil:
                return [first, "\(unlock) \(code.rawValue) --always\(commandGap)always, in this repo"]
            case .losesWork?:
                return [first, "no always for this one: it loses work"]
            case .rewritesShared?:
                return [first, "no always for this one: it rewrites a shared branch"]
            case .some:
                return [first]
            }
        case .earlierCode:
            return ["the earlier code still works:\(commandGap)\(unlock) list"]
        case .approveInRV:
            return ["approve it in RV"]
        case .ownerRuns(let command):
            return ["run\(commandGap)\(command)"]
        case .runYourself:
            return ["run it yourself, in your terminal"]
        case .pinned(let personLine, _):
            return [personLine, "no unlock for this one · \(CommandVocabulary.Alias.why.invocation)"]
        case .nothingToDo(let proved):
            return [proved ? "nothing to do. rv tested this exact stop when it installed." : "nothing to do."]
        }
    }

    var agentLines: [String] {
        let unlock = CommandVocabulary.Alias.unlock.invocation
        let wait = CommandVocabulary.Command.wait.invocation
        let name = owner.spoken
        var lines: [String] = []
        switch step {
        case .pinned, .nothingToDo, .runYourself:
            lines.append("rv stopped this. \(dontRetry)")
        default:
            lines.append(headlineIsHarm ? "rv stopped this: it \(headline)." : "rv stopped this: \(headline).")
        }
        if let again { lines.append(agentLabel("Again:") + again) }
        if let safer {
            if let agentFollowUp {
                // The note speaks to the person ("Claude saves it"); the
                // agent reads its own next step instead.
                lines.append(agentLabel("Do now:") + safer)
                lines.append(agentLabel("") + agentFollowUp)
            } else {
                lines.append(agentLabel("Do now:") + safer + (saferNote.map { "\(commandGap)(\($0))" } ?? ""))
            }
        }
        let tail = agentLabel("")
        switch step {
        case .unlock(let code):
            if AlwaysAllowRefusal.refusal(for: rule) == nil {
                lines.append("If you need it: ask \(name) to run\(commandGap)\(unlock) \(code.rawValue)")
                lines.append(tail + "(once) or\(commandGap)\(unlock) \(code.rawValue) --always\(commandGap)(this repo), then")
                lines.append(tail + "\(wait) \(code.rawValue)\(commandGap)and run it again. Don't reword it.")
            } else {
                lines.append("If \(name) wants it: ask them to run\(commandGap)\(unlock) \(code.rawValue),")
                lines.append(tail + "then wait with\(commandGap)\(wait) \(code.rawValue)\(commandGap)and run it once.")
                lines.append("Never ask for --always on this one.")
            }
        case .earlierCode:
            lines.append("If you need it: \(earlierPendingUnlockLine(owner: owner)). Don't reword it.")
        case .approveInRV:
            lines.append("If you need it: \(approveInRVLine(owner: owner)). Don't reword it.")
        case .ownerRuns(let command):
            lines.append("If you need it: \(ownerRunsLine(command, owner: owner)).")
        case .runYourself:
            lines.append(agentLabel("\(ownerLabel):") + "only \(name) can run it, in their own terminal.")
        case .pinned(_, let agentLine):
            lines.append(agentLabel("\(ownerLabel):") + agentLine)
        case .nothingToDo:
            if let agentHint { lines.append(agentHint) }
            lines.append("Don't ask \(name) to run this.")
        }
        return lines
    }

    private var ownerLabel: String { owner.firstName ?? "Owner" }
}

/// `Safer  `, `You    ` (7 wide, as the launch card sets it).
func cardLabel(_ label: String) -> String {
    label + String(repeating: " ", count: max(1, 7 - label.count))
}

/// `Do now:  `, `Chris:   ` (9 wide): the agent text's label column.
func agentLabel(_ label: String) -> String {
    label + String(repeating: " ", count: max(1, 9 - label.count))
}

// MARK: - Composing a card

/// The card for an evaluated deny of `command` (`subject` is its redacted
/// first line; nil for a file tool's stop, which has no command).
public func stopCard(
    command: ShellCommand?,
    deny: Deny,
    kind: StopKind,
    unlock: AllowOnceUnlockMint?,
    voice: StopVoice,
    host: HookHost? = nil
) -> StopCard {
    let advice = voice.advice(deny.ruleID)
    let preview = command.map(hookDenyCommandPreview)
    let facts = preview.flatMap { StopFacts.read(rule: deny.ruleID, preview: $0, host: host) } ?? StopFacts()
    let reach = StopReach(rule: deny.ruleID)
    let harm = facts.harm ?? advice?.harm.map(singleLine)
    let saferRaw = voice.saferCommand(for: deny.ruleID, command: command, host: host)
    let safer = saferRaw.map(singleLine).flatMap { $0.isEmpty || namesAWayPast($0) ? nil : $0 }
    let saferNote = safer == nil ? nil : (facts.saferCommand != nil ? facts.saferNote : advice?.saferNote.map(singleLine))
    let step = cardStep(
        kind: kind, unlock: unlock, deny: deny, facts: facts, advice: advice, owner: voice.owner)
    return StopCard(
        verdict: CommandVocabulary.Glyph.stopped.word,
        headline: harm ?? stopWhy(deny.reason, command: command),
        headlineIsHarm: harm != nil,
        fact: facts.fact,
        safer: safer,
        saferNote: saferNote,
        agentFollowUp: safer == nil ? nil : facts.agentFollowUp.map { $0.replacingOccurrences(of: "OWNER", with: voice.owner.spoken) },
        dontRetry: facts.dontRetry ?? "Don't retry it or a variant of it.",
        agentHint: facts.agentHint,
        step: step,
        reach: reach,
        rule: deny.ruleID,
        keepsCopy: reach == .losesWork && deny.ruleID.pattern != "stash-clear",
        again: stopStreakNote(voice.streak),
        owner: voice.owner
    )
}

private func cardStep(
    kind: StopKind, unlock: AllowOnceUnlockMint?, deny: Deny, facts: StopFacts, advice: StopAdvice?,
    owner: OwnerName
) -> StopCardStep {
    if let nothing = facts.nothingToDo {
        return .nothingToDo(provedAtInstall: nothing)
    }
    switch unlock {
    case .code(let code):
        return .unlock(code)
    case .earlierPending:
        return .earlierCode
    case nil:
        break
    }
    if case .ask(let recorded) = kind {
        #if os(macOS)
        if recorded { return .approveInRV }
        #else
        _ = recorded
        #endif
        if let step = ownerRepairStep(in: deny.reason) { return .ownerRuns(step) }
        return .runYourself
    }
    if let step = ownerRepairStep(in: deny.reason) { return .ownerRuns(step) }
    let name = owner.spoken
    let agentLine = facts.pinnedAgentLine?.replacingOccurrences(of: "OWNER", with: name)
        ?? pinnedAgentLine(advice?.whoActs, owner: owner)
    let personLine = facts.pinnedPersonLine ?? pinnedPersonLine(advice?.whoActs)
    return .pinned(personLine: personLine, agentLine: agentLine)
}

/// The pack's `who_acts`, which speaks to the person ("you, in your own
/// terminal, after checking no one else pushed"), as the person's line.
private func pinnedPersonLine(_ whoActs: String?) -> String {
    guard let whoActs, whoActs.trimmingCharacters(in: .whitespaces).isEmpty == false else {
        return "run it yourself, in your terminal"
    }
    let text = singleLine(whoActs)
    let lower = text.lowercased()
    guard lower == "you" || lower.hasPrefix("you,") || lower.hasPrefix("you ") else { return text }
    let rest = String(text.dropFirst(3)).replacingOccurrences(of: "your own", with: "your")
    return "run it yourself" + rest
}

/// The same, as the agent reads it: only the owner can run it.
private func pinnedAgentLine(_ whoActs: String?, owner: OwnerName) -> String {
    let base = "only \(owner.spoken) can run it"
    guard let whoActs, whoActs.trimmingCharacters(in: .whitespaces).isEmpty == false else {
        return base + ", in their own terminal."
    }
    let text = singleLine(whoActs)
    let lower = text.lowercased()
    guard lower == "you" || lower.hasPrefix("you,") || lower.hasPrefix("you ") else {
        return "don't ask \(owner.spoken) to run this (\(text))."
    }
    let rest = String(text.dropFirst(3)).replacingOccurrences(of: "your own", with: "their own")
        .replacingOccurrences(of: "your ", with: "their ")
    return base + rest + "."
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

    static func read(rule: RuleID, preview: String, host: HookHost?) -> StopFacts? {
        if let download = DownloadPipe(preview), rule == BuiltinRule.unwrapLimited.ruleID {
            return download.facts(host: host)
        }
        if rule.pack == .coreFilesystem, let facts = rmFacts(rule: rule, preview: preview) {
            return facts
        }
        if StopReach(rule: rule) == .rewritesShared, let push = GitPushWords(preview) {
            return push.facts(rule: rule)
        }
        return nil
    }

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
                fact: "nothing brings it back, so there's no unlock",
                agentHint: "If you meant a folder in the project, name it: rm -rf ./build",
                nothingToDo: preview == HookProof.command)
        }
        let outside = target.hasPrefix("/") || target.hasPrefix("~") || target.hasPrefix("$HOME")
            || target.hasPrefix("${HOME}") || target.hasPrefix("..")
        guard target.count <= 80, target.contains("[redacted]") == false else { return nil }
        return StopFacts(harm: outside ? "deletes a folder outside this project" : nil, fact: target)
    }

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
            pinnedPersonLine: "trust it? run it yourself, in your terminal",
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
