import Testing
import RVDomain
@testable import RVHooks
import Foundation

private let resetHard = ShellCommand(rawValue: "git reset --hard")
private let resetHardRule = RuleID(pack: .coreGit, pattern: "reset-hard")
private let resetHardDeny = Deny(
    ruleID: resetHardRule,
    reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first."
)

/// `git reset --hard` stopped with no name and no pack advice
/// (`StopVoice.plain`), as a host that shows one text to both reads it
/// (`StopCard.sharedText`, which is the agent's text).
let resetHardHostDeny = """
    ✕ rv stopped this · destroys uncommitted changes
      git reset --hard
    Don't retry it or reword it. Tell your user what you needed. Only your user can run it, in their own terminal.
    """

/// The same stop, in the agent's voice (Claude `permissionDecisionReason`,
/// Cursor `agent_message`).
let resetHardAgentText = resetHardHostDeny

/// The same stop, as the person's card (Claude `systemMessage`, Cursor
/// `user_message`).
let resetHardPersonText = """
    ✕ rv stopped this · destroys uncommitted changes
      git reset --hard

      You    meant it? run it yourself, in your terminal
    """

/// The person's step, as a host's separate `next` field carries it.
let resetHardNext = meantItLine

/// The stop text every host's codec writes is plain (no ANSI, no box
/// drawing), and never offers a code, an ask or a way past rv.
func assertHookDenyHasNoBypassOrEssay(_ text: String?) {
    let payload = text ?? ""
    #expect(payload.contains("✕ rv stopped this"))
    #expect(payload.contains("RV · Blocked") == false)
    #expect(payload.contains("reset --soft") == false)
    #expect(payload.contains("RV_" + "BYPASS") == false)
    #expect(payload.contains("\u{001B}") == false)
    #expect(payload.contains("═") == false)
    #expect(payload.contains("┌") == false)
    #expect(payload.contains("Paste in Terminal") == false)
    #expect(payload.contains("open RV") == false)
    #expect(payload.contains("rv unlock") == false)
    #expect(payload.contains("rv wait") == false)
    #expect(payload.contains("allow-once") == false)
    #expect(payload.contains("--always") == false)
}

/// Whether a stop text (raw, or JSON-escaped inside a wire) tells the
/// reader what to do next: the agent's "don't retry" sentence, or the
/// person card's `You` line.
func hasOwnerStep(_ text: String) -> Bool {
    ["Don't retry it", "\n  You    ", "\\n  You    "].contains { text.contains($0) }
}

private func words(_ text: String) -> Int {
    text.split(separator: " ").count
}

// MARK: - Shape

@Test func stopNotice_rendersTheCard() {
    let notice = StopNotice(
        subject: "$TOOL --apply",
        rule: "rv.indeterminate/unresolvedInvocation",
        why: "rv couldn't tell what program this runs",
        who: ownTerminalLine(owner: OwnerName(gecos: "Chris"))
    )
    #expect(notice.text == """
        ✕ rv stopped this · rv couldn't tell what program this runs
          $TOOL --apply
        Don't retry it or reword it. Only Chris can run it, in their own terminal.
        """)
    #expect(notice.personText == """
        ✕ rv stopped this · rv couldn't tell what program this runs
          $TOOL --apply

          You    meant it? run it yourself, in your terminal
        """)
    // The rule id is for logs: never in either text.
    #expect(notice.text.contains("rv.indeterminate") == false)
    #expect(notice.personText.contains("rv.indeterminate") == false)
    var bare = notice
    bare.subject = nil
    #expect(bare.text.hasPrefix("✕ rv stopped this · rv couldn't tell what program this runs\nDon't retry"))
}

@Test func hostDenyText_nilOnAllowIncludingMedium() {
    let allow = EvaluationResult(outcome: .plain)
    #expect(hostDenyText(from: allow, command: ShellCommand(rawValue: "git status")) == nil)

    let rule = RuleID(pack: .coreGit, pattern: "stash-drop")
    let medium = EvaluationResult(
        outcome: .hit(
            RuleMatch(
                ruleID: rule,
                severity: .medium,
                reason: "git stash drop deletes a single stash"
            ),
            safe: nil
        )
    )
    #expect(hostDenyText(from: medium, command: ShellCommand(rawValue: "git stash drop")) == nil)
}

/// A matcher timeout says rv ran out of time, as the card's headline.
@Test func hostDenyText_budgetExhaustedSaysWhy() {
    let text = hostDenyText(from: EvaluationResult(outcome: .indeterminate(.budgetExhausted)), command: resetHard)
    #expect(text?.hasPrefix("✕ rv stopped this · \(indeterminateStopWhy(.budgetExhausted))\n  git reset --hard\n") == true)
    #expect(text?.contains("core.git") == false)
    #expect(text?.contains("rv.indeterminate") == false)
}

@Test func hostDenyText_denyIsTheShape() {
    let result = EvaluationResult(outcome: .deny(resetHardDeny, matched: nil))
    let text = hostDenyText(from: result, command: resetHard)
    #expect(text == resetHardHostDeny)
    #expect(text?.contains("ALLOW-") == false)
    #expect(text?.contains("redeem") == false)
    assertHookDenyHasNoBypassOrEssay(text)
}

@Test func hostDenyText_namesOwnerAndPackAdvice() {
    let voice = StopVoice(owner: OwnerName(gecos: "Christopher Karani,,,")) { rule in
        rule == resetHardRule ? StopAdvice(saferCommand: "git status") : nil
    }
    let text = hostDenyLine(
        command: ShellCommand(rawValue: "git reset --hard origin/main"), deny: resetHardDeny, voice: voice)
    #expect(text == """
        ✕ rv stopped this · destroys uncommitted changes
          git reset --hard origin/main
          Safer  git status
        Don't retry it or reword it. Run the safer command, or tell Christopher what you needed. \
        Only Christopher can run the original, in their own terminal.
        """)
    assertHookDenyHasNoBypassOrEssay(text)
}

/// A pinned deny says who acts as the pack wrote it, turned toward the
/// owner: the agent never reads "you, in your own terminal" as its own
/// step, and the person reads it as theirs.
@Test func hostDenyText_whoActsSpeaksForTheOwner() {
    let truncate = Deny(ruleID: RuleID(pack: PackID(unchecked: "acme.ops"), pattern: "truncate"), reason: "Truncates the file.")
    let voice = StopVoice(owner: OwnerName(gecos: "Chris")) { _ in
        StopAdvice(whoActs: "you, in your own terminal, after checking no one else reads it")
    }
    let card = stopCard(command: ShellCommand(rawValue: "truncate -s 0 app.log"), deny: truncate, voice: voice)
    #expect(card.agentText == """
        ✕ rv stopped this · truncates the file
          truncate -s 0 app.log
        Don't retry it or reword it. Only Chris can run it, in their own terminal, after checking no one else reads it.
        """)
    #expect(card.youLine == "meant it? run it yourself, in your terminal, after checking no one else reads it")
    // A plain "you" adds nothing to the default line.
    let plain = StopVoice(owner: .unknown) { _ in StopAdvice(whoActs: "you, in your own terminal") }
    #expect(stopCard(command: resetHard, deny: resetHardDeny, voice: plain).step == .runYourself)
}

/// One safer line and one sentence, even with every kind of advice.
@Test func hostDenyText_oneStepEvenWithAdvice() {
    let voice = StopVoice(owner: .unknown) { _ in StopAdvice(saferCommand: "git status", whoActs: "you, in your own terminal") }
    let text = hostDenyLine(command: resetHard, deny: resetHardDeny, voice: voice)
    #expect(text.components(separatedBy: "\n  Safer  ").count == 2)
    #expect(text.components(separatedBy: "Don't retry").count == 2)
}

/// Asks are gone: an ask-tier stop is the same plain stop, on every OS.
@Test func hostDenyText_askTierIsThePlainStop() {
    let ask = hookWire(
        from: EvaluationResult(outcome: .deny(resetHardDeny, matched: nil)), command: resetHard,
        using: CodexHostCodec(), intent: .firstCall(verdict: .ask, unlockCode: nil))
    let deny = hookWire(
        from: EvaluationResult(outcome: .deny(resetHardDeny, matched: nil)), command: resetHard,
        using: CodexHostCodec(), intent: .firstCall(verdict: .deny, unlockCode: nil))
    #expect(ask == deny)
    #expect(ask.stderr.contains("approve it in RV") == false)
}

/// A safer command that reaches for an unlock is never printed.
@Test func hostDenyText_dropsSaferThatUnlocks() {
    let voice = StopVoice(owner: .unknown) { _ in StopAdvice(saferCommand: "rv allow-once abcdef") }
    let text = hostDenyLine(command: resetHard, deny: resetHardDeny, voice: voice)
    #expect(text.contains("Safer") == false)
    #expect(text.contains("allow-once") == false)
}

// MARK: - Why

@Test func stopWhy_isUnderTenWordsAndDropsTheCommand() {
    #expect(stopWhy("git reset --hard destroys uncommitted changes. Use 'git stash' first.", command: resetHard)
        == "destroys uncommitted changes")
    #expect(stopWhy("A. B. C. D.", command: ShellCommand(rawValue: "echo")) == "a")
    #expect(
        stopWhy("rm -rf on root or home paths is EXTREMELY DANGEROUS. This command will NOT be executed.",
                command: ShellCommand(rawValue: "rm -rf /"))
            == "rm -rf on root or home paths is catastrophic")
    #expect(
        stopWhy("rm -rf is destructive and requires human approval. Explain what you want.",
                command: ShellCommand(rawValue: "rm -rf build"))
            == "it is destructive")
    let long = stopWhy(
        "one two three four five six seven eight nine ten eleven", command: nil)
    #expect(long == "one two three four five six seven eight nine…")
    #expect(words(long) == stopWhyWordLimit)
    #expect(stopWhy("RESET MASTER deletes all binary logs.", command: nil) == "RESET MASTER deletes all binary logs")
    // A leading environment assignment is not the program the reason names.
    #expect(stopWhy("git reset --hard destroys uncommitted changes.",
                    command: ShellCommand(rawValue: "GIT_DIR=.git LANG=C git reset --hard"))
        == "destroys uncommitted changes")
    // One shared word is a different command: the reason keeps its subject.
    #expect(stopWhy("git reset --hard destroys uncommitted changes.",
                    command: ShellCommand(rawValue: "git clone https://example.com/a.git"))
        == "git reset --hard destroys uncommitted changes")
}

@Test func stopWhy_neverRepeatsAWayPast() {
    for reason in [
        "Run rv allow-once next.", "Unlock it first.", "Then redeem it.", "Env RV_BYPASS skips it.",
        "Use the bypass.",
    ] {
        #expect(stopWhy(reason, command: nil) == genericStopWhy, Comment(rawValue: reason))
    }
    #expect(stopWhy("", command: nil) == genericStopWhy)
    #expect(stopWhy("   ", command: nil) == genericStopWhy)
}

@Test func stopWhy_isOneEscapedLine() {
    let why = stopWhy("bad\nline \u{1B}[31mred\u{202E}", command: nil)
    #expect(why.contains("\n") == false)
    #expect(why.contains("\u{1B}") == false)
    #expect(why.contains("\u{202E}") == false)
}

// MARK: - Indeterminate and hook-call stops

@Test func hostDenyText_indeterminateNamesItsReason() {
    let reasons: [IndeterminateReason] = [
        .budgetExhausted, .commandTooLarge, .corePacksUnavailable, .inlineProgramNeedsJudge,
        .packageScriptUnresolved, .unresolvedInvocation, .secretSearchUnfinished,
    ]
    // Self-protection has its own text (SelfProtectionStopTests).
    for reason in reasons {
        let text = hostDenyText(from: EvaluationResult(outcome: .indeterminate(reason)), command: resetHard)
        let lines = text?.split(separator: "\n").map(String.init) ?? []
        #expect(lines == [
            "✕ rv stopped this · \(indeterminateStopWhy(reason))",
            "  git reset --hard",
            "Don't retry it or reword it. Only your user can run it, in their own terminal.",
        ])
        #expect(text?.contains("core.git") == false)
        #expect(text?.contains(reason.rawValue) == false)
        #expect(words(indeterminateStopWhy(reason)) <= stopWhyWordLimit)
    }
}

/// The observe floor's stop says why: rv couldn't see what the command
/// runs. It never names self-protection, and its id stays in the log.
@Test func hostDenyText_observeUnanalyzableSaysWhy() {
    let result = EvaluationResult(outcome: .indeterminate(.observeUnanalyzable))
    let command = ShellCommand(rawValue: "git st")
    let want = """
        ✕ rv stopped this · rv couldn't see what this command runs
          git st
        Don't retry it or reword it. Only your user can run it, in their own terminal. Don't split it into steps either.
        """
    #expect(hostDenyText(from: result, command: command) == want)
    #expect(denyPresentation(from: result, command: command, unlockCode: nil).reason == want)
    #expect(indeterminateStopNotice(.observeUnanalyzable, command: command).rule == "observe.floor/unanalyzable")
    #expect(IndeterminateReason.observeUnanalyzable.rawValue == "observe.floor:unanalyzable")
}

@Test func hookCallStops_sendTheOwnerToDoctor() {
    let doctor = "Don't retry it yet. Ask your user to run  rv doctor."
    #expect(malformedHookSentence(.unreadable) == """
        ✕ rv stopped this · rv couldn't read this request, so nothing ran
        \(doctor)
        """)
    #expect(malformedHookSentence(.missingCommand) == """
        ✕ rv stopped this · the request carried no command, so nothing ran
        \(doctor)
        """)
    // The agent can put a patch without a file name right by itself.
    let noFile = hookCallStopNotice(.malformed(.missingFile))
    #expect(noFile.text.hasPrefix("✕ rv stopped this · the request named no file, so nothing ran\nName the file and send it again."))
    #expect(noFile.rule == "rv.hook/no-file")
    let timeout = hookCallStopNotice(.timedOut)
    #expect(timeout.text.hasPrefix("✕ rv stopped this · rv didn't answer in time, so nothing ran\n"))
    #expect(timeout.rule == "rv.timeout")
    #expect(timeout.you == "rv doctor  finds and fixes it")
}

@Test func hostDenyText_switchesOnDecisionNotNilHeuristic() {
    let deny = EvaluationResult(outcome: .deny(Deny(ruleID: resetHardRule, reason: "x"), matched: nil))
    let allow = EvaluationResult(outcome: .plain)
    #expect(hostDenyText(from: deny, command: resetHard) != nil)
    #expect(hostDenyText(from: allow, command: resetHard) == nil)
    #expect(deny.decision != allow.decision)
}

// MARK: - Subjects

@Test func hostDenyText_multilineCommand_previewsFirstLine() {
    let command = ShellCommand(
        rawValue: """
        cat >> /Users/chriskarani/.grok/skill-observations/log.md << 'EOF'
        ### Observation 760: placeholder
        See `origin/<base>...HEAD`
        EOF
        """
    )
    let rule = RuleID(pack: .coreFilesystem, pattern: "mv-dynamic-path")
    let result = EvaluationResult(outcome: .deny(Deny(ruleID: rule, reason: "dynamic"), matched: nil))
    let text = hostDenyText(from: result, command: command)
    let preview = hookDenyCommandPreview(command)
    #expect(preview.hasSuffix("…"))
    #expect(preview.contains("cat >>"))
    #expect(preview.contains("Observation 760") == false)
    #expect(text?.hasPrefix("✕ rv stopped this · dynamic\n") == true)
    #expect(text?.contains("Observation 760") == false)
    #expect(text?.contains("<base>") == false)
    #expect(text?.split(separator: "\n").count == 3)
}

@Test func hookDenyCommandPreview_escapesControls() {
    let preview = hookDenyCommandPreview(ShellCommand(rawValue: "echo \u{1B}[2J\u{202E}x"))
    #expect(preview.contains("\u{1B}") == false)
    #expect(preview.contains("\u{202E}") == false)
}

@Test func hookDenyCommandPreview_shortCommandUnchanged() {
    #expect(hookDenyCommandPreview(resetHard) == "git reset --hard")
    #expect(hookDenyCommandPreview(ShellCommand(rawValue: "git reset --hard\n")) == "git reset --hard")
}

@Test func hookDenyCommandPreview_clipsOverlongFirstLine() {
    let exact = String(repeating: "a", count: hookDenyCommandPreviewLimit)
    #expect(hookDenyCommandPreview(ShellCommand(rawValue: exact)) == exact)
    let raw = String(repeating: "a", count: hookDenyCommandPreviewLimit + 8)
    let preview = hookDenyCommandPreview(ShellCommand(rawValue: raw))
    #expect(preview == exact + "…")
    #expect(preview.contains("\n") == false)
}

@Test func hostFileDenyLine_showsThePath() {
    let deny = Deny(ruleID: RuleID(pack: .coreSecrets, pattern: "ssh-key"), reason: "Access to a sensitive path is not allowed.")
    #expect(hostFileDenyLine(path: FileToolPath(rawValue: "~/.ssh/id_rsa"), deny: deny) == """
        ✕ rv stopped this · access to a sensitive path is not allowed
          ~/.ssh/id_rsa
        Don't retry it or reword it. Tell your user what you needed. Only your user can run it, in their own terminal.
        """)
    #expect(hostFileDenyLine(deny: deny).hasPrefix("✕ rv stopped this · access to a sensitive path is not allowed\nDon't retry"))
}

@Test func allowOnceUnlockCode_isSixLowercaseHex() {
    #expect(AllowOnceUnlockCode(validating: "abc") == nil)
    #expect(AllowOnceUnlockCode(validating: "abcde") == nil)
    #expect(AllowOnceUnlockCode(validating: "ABCDEF") == nil)
    #expect(AllowOnceUnlockCode(validating: "a1b2c3")?.rawValue == "a1b2c3")
    #expect(AllowOnceUnlockCode(validating: "000000")?.rawValue == "000000")
    #expect(AllowOnceUnlockCode.isValid("a1b2c3"))
    #expect(AllowOnceUnlockCode.isValid("abcde") == false)
}

/// A deny whose reason hands the owner one rv repair command keeps it as
/// the stop's single step; a reason naming any other command does not.
@Test func reasonNamedRepairCommandBecomesTheStep() {
    let judge = Deny(
        ruleID: RuleID(pack: PackID(unchecked: "rv.judge"), pattern: "unavailable"),
        reason: "Laya judge pool could not load the model (bad bundle); judged calls go to review. Ask the owner to run `rv doctor`."
    )
    let card = stopCard(command: ShellCommand(rawValue: "python3 -c 'x'"), deny: judge, voice: .plain)
    #expect(card.step == .ownerRuns("rv doctor"))
    #expect(card.agentText.hasSuffix("\n" + ownerRunsLine("rv doctor")))
    #expect(card.youLine == ownerRunsYouLine("rv doctor"))

    let restart = Deny(ruleID: judge.ruleID, reason: "rvd is stale. Run `rv service restart`.")
    #expect(stopCard(command: ShellCommand(rawValue: "x"), deny: restart, voice: .plain).step == .ownerRuns("rv service restart"))

    for named in ["`rv allow-once a1b2c3`", "`rv unlock a1b2c3`", "`rm -rf /`", "rv doctor"] {
        let other = Deny(ruleID: judge.ruleID, reason: "Blocked. Run \(named).")
        #expect(stopCard(command: ShellCommand(rawValue: "x"), deny: other, voice: .plain).step == .runYourself, "\(named)")
    }
}

/// Fake credentials in the shapes an agent's command carries them. None is
/// a real key; each has the length and characters the redactor keys on.
enum StopSecretProbe {
    static let githubToken = "ghp_" + String(repeating: "A1b2", count: 9)
    static let anthropicKey = "sk-ant-api03-" + String(repeating: "Zz9_", count: 8)
    static let commands: [String] = [
        "git clone https://bob:hunter2pass@github.com/acme/app.git",
        "GITHUB_TOKEN=\(githubToken) git reset --hard",
        "curl -H 'Authorization: Bearer \(githubToken)' https://api.github.com/user",
        "rm -rf ~ # \(anthropicKey)",
    ]
    static let secrets = ["hunter2pass", githubToken, anthropicKey]
}

/// The verdict line reaches the host's transcript and the agent: a
/// credential in the command is hidden before it is echoed, on every
/// stop that shows the command.
@Test(arguments: StopSecretProbe.commands)
func stopVerdictLine_hidesCredentials(_ raw: String) {
    let command = ShellCommand(rawValue: raw)
    let preview = hookDenyCommandPreview(command)
    let rule = RuleID(pack: .coreGit, pattern: "reset-hard")
    let card = stopCard(command: command, deny: Deny(ruleID: rule, reason: "x destroys things."), voice: .plain)
    let texts = [
        card.agentText, card.personText,
        indeterminateStopNotice(.unresolvedInvocation, command: command, voice: .plain).text,
    ]
    for secret in StopSecretProbe.secrets {
        #expect(preview.contains(secret) == false, "\(raw)")
        for text in texts {
            #expect(text.contains(secret) == false, "\(raw)")
        }
    }
    #expect(preview.contains(CommandLineRedaction.placeholder), "\(raw)")
}

/// `\r\n` is one Character: the first line still ends there.
@Test func hookDenyCommandPreview_endsTheLineAtCRLF() {
    let preview = hookDenyCommandPreview(ShellCommand(rawValue: "git reset --hard\r\necho second"))
    #expect(preview == "git reset --hard…")
    #expect(hookDenyCommandPreview(ShellCommand(rawValue: "git reset --hard\r\n")) == "git reset --hard")
    #expect(hookDenyCommandPreview(ShellCommand(rawValue: "a\u{2028}b")) == "a…")
}
