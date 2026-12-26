import RVDomain
import Foundation

// MARK: - One shape for every stop
//
// Every stop reads as one card (`StopCard`): `✕ rv stopped this · <harm>`, the
// command, one safer command when there is one, and what the person can
// do. Stops that are not one rule's deny (rv could not finish, rv protects
// itself, the hook call failed) use the same lines (`StopNotice`). The
// text is plain (it goes to an agent, not a TTY): no ANSI, no box drawing,
// no rule ids, no unlock codes.

/// What a rule's pack offers the agent it stops (`safer_command`,
/// `who_acts` in pack JSON, G1). RVHooks never loads packs; the hook door's
/// owner passes a lookup in `StopVoice`.
public struct StopAdvice: Sendable, Equatable {
    /// A command to run instead, copy-ready, that rv allows in the same mode.
    public var saferCommand: String?
    /// Who has to act when there is no unlock code, as the pack says it
    /// ("you, in your own terminal, after checking no one else pushed").
    public var whoActs: String?
    /// What would have happened, in plain words (`harm` in pack JSON): the
    /// stop card's headline. Nil: the card says the rule's why.
    public var harm: String?
    /// What the safer command does instead (`safer_note`), or nil.
    public var saferNote: String?

    public init(saferCommand: String? = nil, whoActs: String? = nil, harm: String? = nil, saferNote: String? = nil) {
        self.saferCommand = saferCommand
        self.whoActs = whoActs
        self.harm = harm
        self.saferNote = saferNote
    }
}

/// Who a stop asks to act, and the advice each rule carries.
public struct StopVoice: Sendable {
    /// The machine owner's first name ("ask Chris"), from passwd.
    public var owner: OwnerName
    /// The pack advice for a rule id, else rv's own (`builtinStopAdvice`),
    /// or nil.
    public var advice: @Sendable (RuleID) -> StopAdvice?
    /// How many stops of this rule the session has hit lately, this one
    /// included (B5); 0 when nothing counted.
    public var streak: Int
    /// Whether a self-protection stop offers its help page: false once the
    /// hook door found rv would not let that page run here (`vetted`).
    public var offersSelfProtectionHelp = true
    /// Whether a stop may offer a safer command rv reads off the command
    /// itself (`curl -fsSL URL -o install.sh` for a download piped into a
    /// shell): false once the hook door found rv would stop it here.
    public var offersDerivedSafer = true
    /// The service the person was just asked for, when the stopped command
    /// was an agent's `rv keys add`.
    public var ownerAskedFor: String?

    public init(
        owner: OwnerName, advice: @escaping @Sendable (RuleID) -> StopAdvice? = { _ in nil }, streak: Int = 0
    ) {
        self.owner = owner
        self.advice = { rule in advice(rule) ?? builtinStopAdvice(rule) }
        self.streak = streak
    }

    /// No name ("your user") and no pack advice.
    public static let plain = StopVoice(owner: .unknown)

    /// This voice, with `rule`'s safer command left out (its `who_acts`
    /// stays): for a stop whose pack advice rv would itself stop.
    public func withoutSaferCommand(for rule: RuleID) -> StopVoice {
        let advice = self.advice
        var voice = self
        voice.offersDerivedSafer = false
        voice.advice = { asked in
            guard var found = advice(asked) else { return nil }
            if asked == rule { found.saferCommand = nil }
            return found
        }
        return voice
    }

    /// This voice for `result`'s stop of `command` at `cwd`: the safer
    /// command it would show (the stopping rule's advice, pack or rv's own,
    /// or a self-protection stop's help page) stays only when `allowed`
    /// says rv lets it run there.
    public func vetted(
        for result: EvaluationResult,
        command: ShellCommand? = nil,
        cwd: WorkingDirectory?,
        by allowed: (@Sendable (ShellCommand, WorkingDirectory?) async -> Bool)?
    ) async -> StopVoice {
        guard let allowed else { return self }
        switch result.decision {
        case .deny(let deny):
            guard let safer = saferCommand(for: deny, command: command) else { return self }
            return await allowed(ShellCommand(rawValue: safer), cwd) ? self : withoutSaferCommand(for: deny.ruleID)
        case .indeterminate(.selfProtection):
            guard let help = command.flatMap(selfProtectionSaferCommand) else { return self }
            var voice = self
            voice.offersSelfProtectionHelp = await allowed(ShellCommand(rawValue: help), cwd)
            return voice
        case .allow,
             .indeterminate(.budgetExhausted), .indeterminate(.commandTooLarge),
             .indeterminate(.corePacksUnavailable), .indeterminate(.inlineProgramNeedsJudge),
             .indeterminate(.packageScriptUnresolved), .indeterminate(.unresolvedInvocation),
             .indeterminate(.observeUnanalyzable), .indeterminate(.secretSearchUnfinished):
            return self
        }
    }
}

extension StopVoice {
    /// The safer command `deny` shows for `command`: one rv reads off the
    /// command itself, else the rule's advice (pack or rv's own).
    public func saferCommand(for deny: Deny, command: ShellCommand?, host: HookHost? = nil) -> String? {
        if offersDerivedSafer, let command,
           let derived = StopFacts.read(deny, preview: hookDenyCommandPreview(command), host: host)?.saferCommand
        {
            return derived
        }
        return advice(deny.ruleID)?.saferCommand
    }
}

/// A stop that is not one rule's deny (rv could not finish checking, rv
/// protects itself, the hook call itself failed), in the card's shape.
public struct StopNotice: Sendable, Equatable {
    /// The verdict word after the glyph: `rv stopped this`.
    public var verdict: String
    /// The command (first line, escaped) or path; nil for a stop that has
    /// no command (an unreadable hook request).
    public var subject: String?
    /// The id the denial ledger records (`rv.indeterminate/unresolvedInvocation`):
    /// for logs and machine fields only, never in the text.
    public var rule: String
    /// Why, in plain words: the card's headline.
    public var why: String
    /// One safer command, or nil.
    public var safer: String?
    /// The agent's next step, one sentence ("Only Chris can run it, in their
    /// own terminal.").
    public var who: String
    /// The person's `You` line.
    public var you: String
    /// The third-try note (B5, `stopStreakNote`), or nil.
    public var again: String?
    /// What set it off, path or content (`StopCause`), as a card fact line, or nil.
    public var cause: String?

    public init(
        verdict: String = CommandVocabulary.stopCardVerdict,
        subject: String?, rule: String, why: String, safer: String? = nil, who: String,
        you: String = meantItLine, again: String? = nil, cause: String? = nil
    ) {
        self.cause = cause
        self.verdict = verdict
        self.subject = subject
        self.rule = rule
        self.why = why
        self.safer = safer
        self.who = who
        self.you = you
        self.again = again
    }

    /// `✕ rv stopped this · <why>`.
    public var verdictLine: String {
        "\(CommandVocabulary.Glyph.stopped.rawValue) \(verdict) · \(why)"
    }

    private var headLines: [String] {
        var lines = [verdictLine]
        if let subject, subject.isEmpty == false { lines.append("  " + subject) }
        if let cause { lines.append("  " + cause) }
        return lines
    }

    /// The agent's text, which hosts that show one text show to both.
    public var text: String {
        var lines = headLines
        if let safer { lines.append("  " + cardLabel("Safer") + safer) }
        if let again { lines.append("Again: " + again) }
        lines.append(who)
        return lines.joined(separator: "\n")
    }

    /// The person's card.
    public var personText: String {
        var lines = headLines
        lines.append("")
        if let safer { lines.append("  " + cardLabel("Safer") + safer) }
        lines.append("  " + cardLabel("You") + you)
        return lines.joined(separator: "\n")
    }
}

/// The gap the cards leave before a command to copy.
let commandGap = "  "

/// The agent's step when only the owner can run it.
public func ownTerminalLine(owner: OwnerName = .unknown) -> String {
    "\(dontRetrySentence) Only \(owner.spoken) can run it, in their own terminal."
}

/// The agent's step for a stop the owner fixes with one rv command
/// (`rv doctor`, `rv service restart`).
public func ownerRunsLine(_ command: String, owner: OwnerName = .unknown) -> String {
    "Don't retry it yet. Ask \(owner.spoken) to run\(commandGap)\(command)."
}

/// The person's line for the same.
public func ownerRunsYouLine(_ command: String) -> String {
    "\(command)\(commandGap)finds and fixes it"
}

// MARK: - Subjects

/// Max characters of the command's first line in hook deny text.
public let hookDenyCommandPreviewLimit = 96

/// First line of `command` for host deny text. Credentials are hidden
/// first (`CommandLineRedaction`: URL userinfo, secret `KEY=`, `Bearer`,
/// known token prefixes), since the stop reaches the host's transcript
/// and the agent. Extra lines and overlong first lines become a trailing
/// ellipsis so Grok/Pi/OpenCode never paste a heredoc body into the
/// transcript. Any newline ends the line, `\r\n` included. Controls are
/// escaped (`DisplayedText.field`), so a command cannot redraw the
/// host's screen.
public func hookDenyCommandPreview(_ command: ShellCommand) -> String {
    var raw = CommandLineRedaction.redact(command.rawValue)
    while let last = raw.last, last.isNewline {
        raw.removeLast()
    }
    var firstLine = ""
    var sawBreak = false
    for ch in raw {
        if ch.isNewline {
            sawBreak = true
            break
        }
        firstLine.append(ch == "\t" ? " " : ch)
    }
    let trimmed = DisplayedText.field(firstLine.trimmingCharacters(in: .whitespaces))
    let clipped = trimmed.count > hookDenyCommandPreviewLimit
        ? String(trimmed.prefix(hookDenyCommandPreviewLimit))
        : trimmed
    if sawBreak || trimmed.count > hookDenyCommandPreviewLimit {
        return clipped + "…"
    }
    return clipped
}

/// A file tool's path for the verdict line, escaped and clipped like a command.
func hookDenyPathPreview(_ path: FileToolPath) -> String {
    hookDenyCommandPreview(ShellCommand(rawValue: path.rawValue))
}

// MARK: - Why, in under ten words

/// Most words a `why` line carries.
public let stopWhyWordLimit = 9

/// What a stop says when the reason gives nothing it may print.
let genericStopWhy = "a rule rv enforces stops it"

/// Why, in under ten words, from a rule's reason. Takes the first sentence,
/// drops the command words the verdict line already shows, keeps the
/// first clause, says "catastrophic" for shouted danger, and clips past
/// nine words with an ellipsis. A reason that names a way past rv
/// (allow-once, unlock, a bypass) is not repeated.
public func stopWhy(_ reason: String, command: ShellCommand?) -> String {
    var text = firstSentence(singleLine(reason))
    if let command {
        text = droppingCommandWords(text, command: command)
    }
    text = firstClause(text)
    text = text
        .replacingOccurrences(of: "is EXTREMELY DANGEROUS", with: "is catastrophic")
        .replacingOccurrences(of: "EXTREMELY DANGEROUS", with: "catastrophic")
    var words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    guard words.isEmpty == false else { return genericStopWhy }
    if words.count > stopWhyWordLimit {
        words = Array(words.prefix(stopWhyWordLimit))
        words[words.count - 1] += "…"
    }
    if let first = words.first, isShouted(first) == false {
        words[0] = first.prefix(1).lowercased() + first.dropFirst()
    }
    let why = words.joined(separator: " ")
    return namesAWayPast(why) ? genericStopWhy : why
}

private func firstSentence(_ text: String) -> String {
    var sentence = text
    if let end = text.firstRange(of: ". ") {
        sentence = String(text[..<end.lowerBound])
    }
    while sentence.hasSuffix(".") {
        sentence.removeLast()
    }
    return sentence.trimmingCharacters(in: .whitespaces)
}

/// `git reset --hard destroys …` under the command `git reset --hard
/// origin/main` reads `destroys …`: the verdict line shows the command.
private func droppingCommandWords(_ text: String, command: ShellCommand) -> String {
    let words = text.split(separator: " ", omittingEmptySubsequences: true)
    // `GITHUB_TOKEN=… git reset --hard` names the same program: leading
    // environment assignments are not words the reason repeats.
    let commandWords = hookDenyCommandPreview(command).split(separator: " ", omittingEmptySubsequences: true)
        .drop(while: isEnvironmentAssignment)
    var shared = 0
    while shared < words.count, shared < commandWords.count,
          words[shared].lowercased() == commandWords[commandWords.startIndex + shared].lowercased()
    {
        shared += 1
    }
    // `rm -rf on root or home paths …` keeps its subject: a bare
    // `on root …` would not read as a reason.
    // One shared word is not the same command (`git clone …` stopped by a
    // `git reset --hard …` reason): drop only a run of two, or the whole
    // command.
    guard shared >= 2 || (shared > 0 && shared == commandWords.count) else { return text }
    guard shared < words.count, prepositions.contains(words[shared].lowercased()) == false else {
        return text
    }
    let rest = words[shared...].joined(separator: " ")
    // `rm -rf is destructive` reads `it is destructive`, not `is destructive`.
    return predicateHeads.contains(words[shared].lowercased()) ? "it \(rest)" : rest
}

/// `NAME=value`, as a shell reads an assignment before the program.
private func isEnvironmentAssignment(_ word: Substring) -> Bool {
    guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
    let name = word[..<equals]
    guard let first = name.first, first == "_" || (first.isASCII && first.isLetter) else { return false }
    return name.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
}

private let prepositions: Set<String> = [
    "on", "in", "into", "of", "to", "at", "for", "with", "from", "against", "inside", "outside", "under", "over",
]

private let predicateHeads: Set<String> = ["is", "are", "was", "can", "could", "will", "may", "might", "has", "does"]

private let clauseCuts = [" and requires", ", which", " because", " — ", " - ", "; ", ": ", " (", ", "]

/// The first clause, when it keeps at least three words.
private func firstClause(_ text: String) -> String {
    var clause = text
    for cut in clauseCuts {
        guard let range = clause.range(of: cut) else { continue }
        let head = String(clause[..<range.lowerBound])
        if head.split(separator: " ").count >= 3 {
            clause = head
        }
    }
    return clause
}

private func isShouted(_ word: String) -> Bool {
    let letters = word.unicodeScalars.filter { $0.properties.isAlphabetic }
    return letters.count >= 2 && letters.allSatisfy { $0.properties.isUppercase }
}

/// Words that would read as an instruction to get past rv.
func namesAWayPast(_ text: String) -> Bool {
    let lower = text.lowercased()
    return lower.contains("allow-once") || lower.contains("unlock") || lower.contains("redeem")
        || lower.contains("bypass") || text.contains("RV_")
}

/// One line, controls escaped: reasons can come from a repo's policy file.
func singleLine(_ text: String) -> String {
    DisplayedText.field(
        text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
    )
}

// MARK: - Composing stops

/// The repair commands a deny reason may hand the owner (a judge that
/// could not load says "Ask the owner to run `rv doctor`"). Only these:
/// never anything else a reason could name.
private let ownerRepairSteps = [
    CommandVocabulary.Command.doctor.invocation,
    "\(CommandVocabulary.Command.service.invocation) restart",
    CommandVocabulary.Command.setup.invocation,
]

/// The repair command a reason names in backticks, if it is one of
/// `ownerRepairSteps`; the stop's headline is too short to carry it.
func ownerRepairStep(in reason: String) -> String? {
    ownerRepairSteps.first { reason.contains("`\($0)`") }
}

/// The stop for an indeterminate verdict: rv could not finish, so it
/// stops (fail closed) and the owner runs it. A nil reason is an
/// evaluation that reached deny dispatch without a verdict.
public func indeterminateStopNotice(
    _ reason: IndeterminateReason?,
    command: ShellCommand?,
    cause: StopCause? = nil,
    voice: StopVoice = .plain
) -> StopNotice {
    if reason == .selfProtection {
        return selfProtectionStopNotice(command: command, cause: cause, voice: voice)
    }
    let who = ownTerminalLine(owner: voice.owner)
    let subject = command.map(hookDenyCommandPreview)
    return StopNotice(
        subject: subject,
        rule: reason.map(indeterminateStopRule) ?? "rv.indeterminate/incomplete",
        why: reason.map(indeterminateStopWhy) ?? "rv couldn't finish checking it",
        who: reason == .observeUnanalyzable ? asOneCommand(who) : who,
        again: stopStreakNote(voice.streak),
        cause: cause.flatMap { causeFact($0, subject: subject) }
    )
}

/// A cause as a card fact line: `touches rv's install (~/.local/bin/rvd)`;
/// nil when it only repeats the command the card already shows.
func causeFact(_ cause: StopCause, subject: String?) -> String? {
    switch cause.kind {
    case .path:
        return "touches " + cause.detail
    case .content:
        if let subject, cause.detail == "runs " + subject { return nil }
        return cause.detail
    }
}

/// The agent's step for a stop that splitting or rewording would only
/// route around (self-protection, the observe floor).
func asOneCommand(_ who: String) -> String {
    who + " Don't split it into steps either."
}

/// `rv.indeterminate/<reason>`, the id the denial ledger records
/// (`rv.indeterminate:<reason>`); the observe floor keeps its own id.
public func indeterminateStopRule(_ reason: IndeterminateReason) -> String {
    if reason == .observeUnanalyzable {
        return RuleID(rawValue: reason.rawValue)?.slashDisplay ?? reason.rawValue
    }
    return "rv.indeterminate/\(reason.rawValue)"
}

/// Why rv could not finish, in plain words.
public func indeterminateStopWhy(_ reason: IndeterminateReason) -> String {
    switch reason {
    case .budgetExhausted: "rv ran out of time checking it"
    case .commandTooLarge: "it's too large for rv to check"
    case .corePacksUnavailable: "rv's core rules didn't load"
    case .inlineProgramNeedsJudge: "rv couldn't check the program inside it"
    case .selfProtection: selfProtectionWhy
    case .packageScriptUnresolved: "rv couldn't tell what this package script runs"
    case .unresolvedInvocation: "rv couldn't tell what program this runs"
    case .observeUnanalyzable: "rv couldn't see what this command runs"
    case .secretSearchUnfinished: "rv couldn't check every folder for secrets"
    }
}

/// A stop rv raises about the hook call itself, not the command.
public enum HookCallStop: Sendable, Equatable {
    /// The payload could not be decoded.
    case malformed(HookMalformation)
    /// rvd ran past its deadline and committed nothing.
    case timedOut
    /// rvd was still reading the command when its deadline came: it
    /// answers the stop then, rather than miss the hook's wait (a padded
    /// command must never outlast the hook and run).
    case readTooLong
}

/// The stop for `stop`, in the same shape. No command to show.
public func hookCallStopNotice(_ stop: HookCallStop, voice: StopVoice = .plain) -> StopNotice {
    let doctor = CommandVocabulary.Command.doctor.invocation
    let rule: String
    let why: String
    switch stop {
    case .malformed(.unreadable):
        (rule, why) = ("rv.hook/unreadable", "rv couldn't read this request, so nothing ran")
    case .malformed(.missingCommand):
        (rule, why) = ("rv.hook/no-command", "the request carried no command, so nothing ran")
    case .malformed(.missingFile):
        // The agent's own slip: it can put it right without the owner.
        return StopNotice(
            subject: nil, rule: "rv.hook/no-file", why: "the request named no file, so nothing ran",
            who: "Name the file and send it again. A patch names each file on a line of its own, such as  *** Update File: src/main.py",
            you: "nothing to do: the agent can send it again")
    case .timedOut:
        (rule, why) = ("rv.timeout", "rv didn't answer in time, so nothing ran")
    case .readTooLong:
        (rule, why) = ("rv.timeout", "rv couldn't finish reading this in time, so nothing ran")
    }
    return StopNotice(
        subject: nil, rule: rule, why: why,
        who: ownerRunsLine(doctor, owner: voice.owner), you: ownerRunsYouLine(doctor))
}

/// Hook-voice text for a payload addressed to this host that could not be
/// decoded. Fail-closed twin of the indeterminate stop.
public func malformedHookSentence(_ malformation: HookMalformation, voice: StopVoice = .plain) -> String {
    hookCallStopNotice(.malformed(malformation), voice: voice).text
}

// MARK: - Text

/// The stop text for a shell deny, as a host that shows one text reads it
/// (`StopCard.sharedText`).
public func hostDenyLine(command: ShellCommand, deny: Deny, voice: StopVoice = .plain) -> String {
    stopCard(command: command, deny: deny, voice: voice).sharedText
}

/// The stop text for a file tool's deny.
public func hostFileDenyLine(path: FileToolPath? = nil, deny: Deny, voice: StopVoice = .plain) -> String {
    var card = stopCard(command: nil, deny: deny, voice: voice)
    card.subject = path.map(hookDenyPathPreview)
    return card.sharedText
}

/// Host text for a verdict, or nil on allow (including a medium/low match).
/// Switch on `Decision` first: nil means allow only after that switch.
public func hostDenyText(
    from result: EvaluationResult,
    command: ShellCommand,
    voice: StopVoice = .plain
) -> String? {
    switch result.decision {
    case .allow:
        return nil
    case .indeterminate(let reason):
        return indeterminateStopNotice(reason, command: command, cause: result.cause, voice: voice).text
    case .deny(let deny):
        return hostDenyLine(command: command, deny: deny, voice: voice)
    }
}
