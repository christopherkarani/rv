import RVDomain

// MARK: - An agent asked for a key
//
// `rv keys add stripe` from an agent is always stopped: only the person
// adds a key. It is also the one self-protection stop that is not an
// attempt on rv, but a need. So rv says it has passed the need on, and
// the agent carries on (approved page, 22 Dec 2026):
//
//     ✕ rv stopped this · only you can add a key
//       rv keys add stripe
//     Only Chris can add a key. rv has asked them for Stripe. Carry on; ...

/// The key `command` would add, when it is exactly `rv keys add <word>`.
func keyAskedFor(_ command: ShellCommand) -> String? {
    guard let words = plainRVInvocation(command), words.count == 4, words[1] == "keys", words[2] == "add",
        words[3].hasPrefix("-") == false
    else { return nil }
    return words[3]
}

extension HookEvaluateWorld {
    /// `voice`, after the person was told an agent needs the key a stopped
    /// `rv keys add` names. Changes no verdict.
    func voice(tellingOwnerOf result: EvaluationResult, command: ShellCommand, cwd: WorkingDirectory?, from voice: StopVoice) async -> StopVoice {
        guard result.decision == .indeterminate(.selfProtection), let key = keyAskedFor(command),
            let title = await askOwnerForKey?(key, cwd)
        else { return voice }
        var voice = voice
        voice.ownerAskedFor = title
        return voice
    }
}

/// The stop for `rv keys add <word>`. With no word that the person was
/// told, the agent is asked to tell them.
func keyAskStopNotice(command: ShellCommand, voice: StopVoice) -> StopNotice {
    let name = voice.owner.spoken
    let typed = command.rawValue
    let told = voice.ownerAskedFor.map {
        "Only \(name) can add a key. rv has asked them for \($0). Carry on; once it's added, your next `rv run <command>` has it."
    }
    return StopNotice(
        subject: hookDenyCommandPreview(command),
        rule: indeterminateStopRule(.selfProtection),
        why: "agents can't add keys",
        who: told ?? "\(dontRetrySentence) Only \(name) can run it: ask them to run\(commandGap)\(typed).",
        you: "run it yourself:\(commandGap)\(typed)",
        again: stopStreakNote(voice.streak)
    )
}
