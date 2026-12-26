import RVDomain
import Foundation

// MARK: - Self-protection, in the card's shape
//
// A command that would weaken rv (`rv uninstall`, `rv secrets set`, `rv
// host mode claude observe`, ...) is rv protecting itself:
//
//     ✕ rv stopped this · agents can't change rv's settings
//       rv secrets set STRIPE_KEY
//
//       You    run it yourself:  rv secrets set STRIPE_KEY
//
// The `You` line names the person's command, the one the agent tried,
// only when it is a plain `rv` invocation that cannot weaken rv (storing a
// key, turning a guard up, `ownerPasteable`); anything else asks them to
// run it in their own terminal. The safer command is that verb's help page
// (`rvHelpPageVerbs`), which self-protection lets through and the hook
// door checks is allowed before it shows it.

public let selfProtectionWhy = "agents can't change rv's settings"

public func selfProtectionStopNotice(
    command: ShellCommand?, cause: StopCause? = nil, voice: StopVoice = .plain
) -> StopNotice {
    if let command, keyAskedFor(command) != nil { return keyAskStopNotice(command: command, voice: voice) }
    let pasteable = command.flatMap(plainRVInvocation).flatMap(ownerPasteable)
    let name = voice.owner.spoken
    let subject = command.map(hookDenyCommandPreview)
    return StopNotice(
        subject: subject,
        rule: indeterminateStopRule(.selfProtection),
        why: selfProtectionWhy,
        safer: voice.offersSelfProtectionHelp ? command.flatMap(selfProtectionSaferCommand) : nil,
        who: pasteable.map { "\(dontRetrySentence) Only \(name) can run it: ask them to run\(commandGap)\($0)." }
            ?? asOneCommand(ownTerminalLine(owner: voice.owner)),
        you: pasteable.map { "run it yourself:\(commandGap)\($0)" } ?? meantItLine,
        again: stopStreakNote(voice.streak),
        cause: cause.flatMap { causeFact($0, subject: subject) }
    )
}

public func selfProtectionSaferCommand(_ command: ShellCommand) -> String? {
    plainRVInvocation(command).flatMap(rvHelpCommand)
}

/// The words of `command` when it is one plain `rv` invocation: `rv`
/// first, then only words made of letters, digits and `._/:=@,+-`. No
/// shell syntax, quotes, variables, globs or second command, and short
/// enough to show whole, so the owner pastes exactly what the agent tried.
func plainRVInvocation(_ command: ShellCommand) -> [String]? {
    let raw = command.rawValue.trimmingCharacters(in: .whitespaces)
    guard raw.count <= hookDenyCommandPreviewLimit else { return nil }
    let words = raw.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    guard words.count >= 2, words[0] == CommandVocabulary.program else { return nil }
    let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/:=@,+-".unicodeScalars)
    guard words.allSatisfy({ $0.unicodeScalars.allSatisfy(allowed.contains) }) else { return nil }
    return words
}

/// The agent's command, for the owner to paste, only when it cannot
/// weaken rv: storing a key (`rv secrets set NAME ...`) or turning a
/// host's guard up (`rv host mode <host> enforce|block`). rv never asks
/// the owner, in its own voice, to run an uninstall, a watch mode, a
/// pause, an allowlist entry or an unlock the agent picked, nor a sign-in:
/// `rv auth vercel login` takes the token already in vercel's own file,
/// which the agent can write. Those get the own-terminal line.
func ownerPasteable(_ words: [String]) -> String? {
    let verbs = Array(words.dropFirst())
    let secrets = CommandVocabulary.Command.secrets.rawValue
    let host = CommandVocabulary.Command.host.rawValue
    switch verbs.first {
    case secrets? where verbs.count >= 3 && verbs[1] == "set" && verbs[2].hasPrefix("-") == false:
        break
    case host? where verbs.count == 4 && verbs[1] == "mode" && ["enforce", "block"].contains(verbs[3]):
        break
    default:
        return nil
    }
    return words.joined(separator: " ")
}

/// The verbs whose help page an agent may read without the judge, and
/// that a self-protection stop may offer: each one's `--help` (also after
/// one subcommand word) only prints help. Verbs that pass their arguments
/// on to another program (`run`, `box`, `opencode`, `workspace`, `mcp`),
/// that evaluate or run what follows (`explain`, `test`, `try`, `check`,
/// `prompt`, `hook`, `term`), and the unlock verbs are left out.
public let rvHelpPageVerbs: [CommandVocabulary.Command] = [
    .wait, .news, .week, .tune, .packs, .protect, .policy, .scan, .service, .setup, .initialize, .uninstall, .doctor,
    .egress, .safety, .blocks, .log, .host, .pause, .observe, .audit, .secrets, .login, .managed, .report,
]

/// `rv <verb> [<sub>] --help` for a plain rv invocation: the verb (one of
/// `rvHelpPageVerbs`) and at most one lowercase subcommand word, the exact
/// form self-protection lets through. Nil for any other verb.
func rvHelpCommand(_ words: [String]) -> String? {
    let verbs = words.dropFirst().prefix(while: isHelpWord).prefix(2)
    guard let verb = verbs.first, rvHelpPageVerbs.contains(where: { $0.rawValue == verb }) else { return nil }
    return ([CommandVocabulary.program] + verbs + ["--help"]).joined(separator: " ")
}

private func isHelpWord(_ word: String) -> Bool {
    guard let first = word.unicodeScalars.first, ("a"..."z").contains(first) else { return false }
    return word.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || $0 == "-" }
}

// MARK: - Advice rv gives for its own rules

/// Advice for rules no pack JSON carries: rv's own secret-path rule for its
/// config dir (S3). Reading `~/.config/rv` is never the way to a key; the
/// names are one command away, and `rv run --secret` uses the value
/// without showing it.
public func builtinStopAdvice(_ rule: RuleID) -> StopAdvice? {
    if rule.rawValue == "core.secrets:home-rv-config" {
        return StopAdvice(saferCommand: CommandVocabulary.Command.secrets.invocation + " list")
    }
    if rule.rawValue == "core.secrets:secret-store-read" {
        return StopAdvice(
            saferCommand: CommandVocabulary.program + " run <command>",
            harm: "shows the agent a key from your Keychain or password manager")
    }
    if rule.rawValue == "core.secrets:rvd-stop" {
        return StopAdvice(whoActs: "you, in your own terminal", harm: "stops rv's service, so nothing checks the agent")
    }
    if rule.rawValue == "core.secrets:program-reads-secret" {
        return StopAdvice(whoActs: "you, in your own terminal", harm: "reads your keys or logins")
    }
    if rule == RVWiringPaths.ruleID { return StopAdvice(harm: builtinHarm(.protectedPathMutation)) }
    guard let builtin = BuiltinRule(rule), let harm = builtinHarm(builtin) else { return nil }
    return StopAdvice(harm: harm)
}

/// The stop card's headline for rv's own action rules (pack rules carry
/// theirs as `harm` in pack JSON). Facts read off the command (a download
/// piped into a shell, the branch a push names) say it more exactly.
private func builtinHarm(_ rule: BuiltinRule) -> String? {
    switch rule {
    case .unwrapLimited: "runs something rv can't read"
    case .remoteSharedBranchMutation: "changes a shared branch on the remote"
    case .remoteBranchMutation: "changes a branch on the remote"
    case .workingTreeDiscard: "throws away changes you haven't committed"
    case .outOfRepoWrite: "writes outside this project"
    case .outOfRepoRead: "reads outside this project"
    case .protectedPathMutation: "changes a file rv protects"
    default: nil
    }
}
