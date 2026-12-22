import RVDomain
import Testing
import RVTheme
@testable import RVCLI
import ArgumentParser
import RVPresentation

@Test func helpTopic_rootInvocations() {
    #expect(HelpDispatch.topic(arguments: []) == .root)
    #expect(HelpDispatch.topic(arguments: ["--help"]) == .root)
    #expect(HelpDispatch.topic(arguments: ["-h"]) == .root)
    #expect(HelpDispatch.topic(arguments: ["help"]) == .root)
    #expect(HelpDispatch.topic(arguments: ["help", "--help"]) == .root)
    #expect(HelpDispatch.topic(arguments: ["help", "help"]) == .help)
}

// Which flags and positionals each command takes is not listed here:
// HelpGrammarTests derives `--help` after every one of them from the parser.

@Test func helpTopic_nestedCommandsShowTheirOwnPage() {
    #expect(HelpDispatch.topic(arguments: ["help", "service", "status"]) == .serviceStatus)
    #expect(HelpDispatch.topic(arguments: ["service", "status", "--help"]) == .serviceStatus)
    #expect(HelpDispatch.topic(arguments: ["service", "start", "--help"]) == .serviceRestart)
    #expect(HelpDispatch.topic(arguments: ["help", "packs", "enable"]) == .packs)
    #expect(HelpDispatch.topic(arguments: ["help", "workspace", "abandon"]) == .workspace)
    #expect(HelpDispatch.topic(arguments: ["workspace", "run", "--microvm", "alpine:3.20", "--help"]) == .workspace)
    #expect(HelpDispatch.topic(arguments: ["workspace", "upload", "src", "--help"]) == .workspace)
}

@Test func helpTopic_passthroughBoundaryKeepsTheCommandsHelp() {
    // A bare `--` is a passthrough boundary: `--help` past it belongs to
    // the executable, never to help dispatch.
    #expect(HelpDispatch.topic(arguments: ["workspace", "run", "--", "--help"]) == nil)
    #expect(HelpDispatch.topic(arguments: ["opencode", "--", "--help"]) == nil)
    #expect(HelpDispatch.topic(arguments: ["workspace", "run", "--rows", "5", "--", "x", "--help"]) == nil)
}

@Test func helpTopic_doesNotStealCommandArgs() {
    #expect(HelpDispatch.topic(arguments: ["test", "git", "status"]) == nil)
    #expect(HelpDispatch.topic(arguments: ["test", "echo", "--help"]) == nil)
    #expect(HelpDispatch.topic(arguments: ["explain", "rm", "-rf", "/"]) == nil)
    #expect(HelpDispatch.topic(arguments: ["service", "status"]) == nil)
    #expect(HelpDispatch.topic(arguments: ["setup"]) == nil)
}

@Test func helpTopic_unknownOptionFollowsTheParser() {
    // ArgumentParser answers an unknown option before --help with its own
    // help, so rv answers with its page; on a passthrough command the
    // unknown option starts the captured command, --help included.
    #expect(HelpDispatch.topic(arguments: ["doctor", "--force", "--help"]) == .doctor)
    #expect(HelpDispatch.topic(arguments: ["explain", "--force", "--help"]) == nil)
    // An option still waiting for its value: the parser reports the
    // missing value, so the help flag is not rv's.
    #expect(HelpDispatch.topic(arguments: ["hook", "--host", "--help"]) == nil)
}

@Test func helpTopic_unknownHelpPathFallsBackToRoot() {
    #expect(HelpDispatch.topic(arguments: ["help", "nope"]) == .root)
}

@Test func helpText_root_includesGroupsAndNext() {
    let text = HelpDispatch.text(.root, palette: colorOffPalette)
    // rv help, round two (2026-12-11): the version, `◆ rv` and the box
    // sentence on one line, the agents on one row, the rest on one line,
    // jobs and their commands on one line each, then the way to ask by job.
    #expect(text.hasPrefix("rv \(ProductVersion.semver)\n\n◆ rv  Your agent gets its own computer. You keep yours.\n"))
    #expect(text.contains("\nStart an agent:\n  claude  codex  agy  pi  opencode  each in its own box"))
    #expect(text.contains("\nEvery day:\n"))
    #expect(text.contains("\nAlso:  log  why  protect  hooks  mcp  doctor  connect  uninstall  try\n"))
    #expect(text.contains("\nExamples:\n  Start Claude in this folder    rv claude\n"))
    #expect(text.hasSuffix("\n> Ask by job: rv help \"undo a delete\"  · every command: rv help all\n"))
    #expect(text.contains("not pushes, API calls or uploads"))
    #expect(text.contains("Stops destructive commands") == false)
    #expect(text.contains("OVERVIEW:") == false)
    #expect(text.contains("SUBCOMMANDS:") == false)
}

/// The second cut (Chris, 2026-12-10): four everyday words, then the nine
/// commands one door down (the rv CLI words page), on one screen inside 80
/// columns. `why` moved down; `rule` folds into `protect`; `setup` runs
/// itself and `doctor` offers it.
@Test func helpText_root_fitsOneScreen() {
    let page = HelpCatalog.page(.root)
    // Round two (Chris, 2026-12-11): the agents to start on one row.
    #expect(page.sections.map(\.heading) == ["Start an agent", "Every day", "Also"])
    let words = page.sections.map { $0.rows.flatMap(HelpCatalog.commands(in:)) }
    #expect(words[0] == ["claude", "codex", "agy", "pi", "opencode"])
    #expect(words[1] == ["rv", "undo", "keys"])
    #expect(Set(words[2]) == ["log", "why", "protect", "mcp", "hooks", "doctor", "connect", "uninstall", "try"])
    for topic in [HelpTopic.root, .all] {
        let lines = HelpDispatch.text(topic, palette: colorOffPalette).split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        #expect(lines.count < 40, "rv help \(topic) is \(lines.count) lines")
        let wide = lines.filter { $0.count > 80 }
        #expect(wide.isEmpty, "rv help \(topic) lines over 80 columns: \(wide)")
    }
}

/// `rv help all` is its own page; `rv help` alone is still the front door.
@Test func helpTopic_all() {
    #expect(HelpDispatch.topic(arguments: ["help", "all"]) == .all)
    #expect(HelpDispatch.topic(arguments: ["help"]) == .root)
    let text = HelpDispatch.text(.all, palette: colorOffPalette)
    #expect(text.hasPrefix("◆ rv help all  Every command. Old names still work.\n"))
}

/// Typos point at the page that names every command.
@Test func unknownCommand_pointsAtHelpAll() {
    let text = UnknownCommand.message(arguments: ["frobnicate"])
    #expect(text?.hasSuffix("  Every command:\n    rv help all\n") == true)
}

/// `rv unlock` and `rv wait` are retired: their pages say so in one line.
@Test func helpText_unlockAndWait_sayRvUsesNoCodes() {
    for topic in [HelpTopic.allowOnce, .wait] {
        let text = HelpDispatch.text(topic, palette: colorOffPalette)
        #expect(text.contains(NoCodes.line), "\(text)")
        #expect(text.contains("--always") == false)
        #expect(text.contains("mint") == false)
    }
}

@Test func helpText_setup_namesTheJSONDocument() {
    let text = HelpDispatch.text(.setup, palette: colorOffPalette, all: true)
    #expect(text.contains("One rv.setup.v1 JSON document"))
    #expect(text.contains("Robot JSON") == false)
}

@Test func helpText_setup_examplesAreSetupOnly() {
    let text = HelpDispatch.text(.setup, palette: colorOffPalette, all: true)
    #expect(text.contains("Examples"))
    #expect(text.contains("  rv setup\n"))
    #expect(text.contains("  rv setup --force\n"))
    #expect(text.contains("  rv setup --robot\n"))
    #expect(text.contains("After setup"))
    #expect(text.contains("rv test 'git reset --hard'"))
    let examplesBlock = text.split(separator: "After setup")[0]
    #expect(examplesBlock.contains("rv test") == false)
}

@Test func helpText_helpMeta_hasNoExamples() {
    let text = HelpDispatch.text(.help, palette: colorOffPalette)
    #expect(text.contains("Examples") == false)
}

@Test func helpText_workspaceListsTheTUICommand() {
    let text = HelpDispatch.text(.workspace, palette: colorOffPalette)
    #expect(text.contains("rv workspace tui [--workspace <project-path>]"))
    #expect(text.contains("Interactive terminal workspace for contained runtimes"))
}

@Test func helpText_workspaceListsTheAbandonCommand() {
    let text = HelpDispatch.text(.workspace, palette: colorOffPalette)
    #expect(text.contains("rv workspace abandon [--workspace <absolute-path>]"))
    #expect(text.contains("Discard a blocked workspace's unpublished volume and restore the saved tree"))
}

@Test func helpText_hook_hasNoFakeFileExamples() {
    let text = HelpDispatch.text(.hook, palette: colorOffPalette)
    #expect(text.contains("Examples") == false)
    #expect(text.contains("event.json") == false)
    #expect(text.contains("Next") == false)
    #expect(text.contains("openclaw, hermes, codex, cursor"))
}

@Test func helpText_uninstall_hasNoPasteableTeardown() {
    let text = HelpDispatch.text(.uninstall, palette: colorOffPalette, all: true)
    #expect(text.contains("Examples") == false)
    #expect(text.contains("After uninstall"))
    // The short page (the one look) has no examples either.
    let short = HelpDispatch.text(.uninstall, palette: colorOffPalette)
    #expect(short.contains("Examples") == false)
    #expect(short.hasPrefix("◆ rv uninstall  "))
}

/// test, term, setup, uninstall and connect take the short page; the full
/// one stays behind `--help --all`.
@Test func helpText_leftoverPagesAreShort() {
    for (topic, word) in [(HelpTopic.test, "test"), (.term, "term"), (.setup, "setup"), (.uninstall, "uninstall"), (.connect, "connect")] {
        let text = HelpDispatch.text(topic, palette: colorOffPalette)
        #expect(text.hasPrefix("◆ rv \(word)  "), "\(text)")
        #expect(text.contains("Usage:"), "\(text)")
        #expect(text.contains("Flags") == false, "\(text)")
        #expect(text.contains("Exit codes") == false, "\(text)")
        #expect(text.hasSuffix("> Every option and note: rv \(word) --help --all\n"), "\(text)")
    }
}

@Test func helpText_service_defersFlagsToStatus() {
    let service = HelpDispatch.text(.service, palette: colorOffPalette)
    #expect(service.contains("  rv service\n"))
    #expect(service.contains("--json") == false)
    #expect(service.contains("Next") == false)

    let status = HelpDispatch.text(.serviceStatus, palette: colorOffPalette)
    #expect(status.contains("  rv service status\n"))
    #expect(status.contains("  rv service status --robot\n"))
    #expect(status.contains("JSON document (same as --robot)"))
    #expect(status.contains("key=value lines"))
    #expect(status.contains("Robot JSON") == false)
    #expect(status.contains("Next") == false)
}

@Test func helpText_leafPagesOmitTitleAndNext() {
    for topic: HelpTopic in [
        .test, .explain, .doctor, .service, .serviceStatus, .hook, .help,
        .packs, .scan, .policy, .allowlist, .safety, .blocks, .workspace,
    ] {
        // The full page (`--help --all`): explain and doctor are short by default.
        let text = HelpDispatch.text(topic, palette: colorOffPalette, all: true)
        #expect(text.hasPrefix("Usage") || text.hasPrefix("\n") == false)
        #expect(text.contains("Next") == false)
        #expect(text.split(separator: "\n").first.map(String.init) == "Usage")
    }
}

@Test func helpText_setupAndUninstallKeepWorkflowNext() {
    let setup = HelpDispatch.text(.setup, palette: colorOffPalette, all: true)
    #expect(setup.contains("After setup"))
    #expect(setup.contains("rv test 'git reset --hard'"))

    let uninstall = HelpDispatch.text(.uninstall, palette: colorOffPalette, all: true)
    #expect(uninstall.contains("After uninstall"))
    #expect(uninstall.contains("rv setup"))
}

@Test func helpText_serviceRestart_isDispatchedAndListed() {
    #expect(HelpDispatch.topic(arguments: ["service", "restart", "--help"]) == .serviceRestart)
    #expect(HelpDispatch.topic(arguments: ["help", "service", "restart"]) == .serviceRestart)
    #expect(HelpDispatch.topic(arguments: ["service", "restart"]) == nil)

    let service = HelpDispatch.text(.service, palette: colorOffPalette)
    #expect(service.contains("restart"))

    let restart = HelpDispatch.text(.serviceRestart, palette: colorOffPalette)
    #expect(restart.split(separator: "\n").first.map(String.init) == "Usage")
    #expect(restart.contains("rv service restart"))
    #expect(restart.contains("rv service start"))
    #if os(Linux)
    #expect(restart.contains("systemctl --user restart"))
    #expect(restart.contains("No systemd user manager"))
    #expect(restart.contains("kickstart") == false)
    #else
    #expect(restart.contains("kickstart"))
    #endif
    #expect(HelpDispatch.topic(arguments: ["service", "start", "--help"]) == .serviceRestart)
    #expect(service.contains("start"))
}

/// Every command a person types is on `rv help all` (the five-word cut
/// hides commands from `rv --help`, never from this page); the commands rv
/// runs for programs (`rv hook`, `rv operator`) keep their own pages.
@Test func helpText_all_listsEveryParserCommand() {
    let listed = Set(HelpCatalog.page(.all).sections.flatMap(\.rows).flatMap(HelpCatalog.commands(in:)))
    let hidden = Set(UnknownCommand.internalCommands.map(\.rawValue)).union(UnknownCommand.retiredCommands)
    let names = RV.configuration.subcommands.compactMap { $0.configuration.commandName }
    // A command shown by its new name (`why` for `explain`) counts.
    let shownAs = Dictionary(grouping: CommandVocabulary.Alias.allCases.filter { $0.words.count == 1 }, by: { $0.runs[0] })
    for name in names where hidden.contains(name) == false {
        let spellings = [name] + (shownAs[name] ?? []).map(\.rawValue)
        #expect(spellings.contains(where: listed.contains), "root help missing \(name)")
    }
    #expect(listed.isDisjoint(with: hidden))
}

@Test func helpTopic_everyParserCommand_resolvesToOwnTopic() {
    let names = RV.configuration.subcommands.compactMap { $0.configuration.commandName }
    #expect(names.isEmpty == false)
    for name in names {
        let viaHelp = HelpDispatch.topic(arguments: ["help", name])
        #expect(viaHelp != nil && viaHelp != .root, "`rv help \(name)` falls back to root")
        let viaFlag = HelpDispatch.topic(arguments: [name, "--help"])
        #expect(viaFlag != nil && viaFlag != .root, "`rv \(name) --help` has no styled topic")
    }
}

@Test func helpText_login_documentsSubcommandsAndFlags() {
    #expect(HelpDispatch.topic(arguments: ["help", "login"]) == .login)
    #expect(HelpDispatch.topic(arguments: ["login", "--help"]) == .login)
    let text = HelpDispatch.text(.login, palette: colorOffPalette)
    #expect(text.split(separator: "\n").first.map(String.init) == "Usage")
    let subcommands = Login.configuration.subcommands.compactMap { $0.configuration.commandName }
    #expect(subcommands.isEmpty == false)
    for name in subcommands {
        #expect(HelpDispatch.topic(arguments: ["login", name, "--help"]) == .login, "`rv login \(name) --help` is not the login page")
        #expect(HelpDispatch.topic(arguments: ["help", "login", name]) == .login, "`rv help login \(name)` is not the login page")
        // The page shows each subcommand by its `rv auth` name (Chris,
        // 2026-12-11); the alias table says which.
        // Sign-in and sign-out name the app first: `rv auth <provider> login`.
        let alias = CommandVocabulary.Alias.allCases.first { $0.runs == ["login", name] }
        let shown = [CommandVocabulary.Alias.authLogin, .authLogout].contains(alias)
            ? "rv auth <provider> \(alias?.words.last ?? name)"
            : alias?.invocation ?? "rv auth [\(name)]"
        #expect(text.contains(shown), "login help missing `\(shown)` for rv login \(name)")
    }
    #expect(HelpDispatch.topic(arguments: CommandAlias.expanded(["help", "auth"])) == .login)
    #expect(HelpDispatch.topic(arguments: CommandAlias.expanded(["auth", "logout", "--help"])) == .login)
    #expect(CommandVocabulary.expand(["auth", "login", "github"]) == .expanded(["login", "connect", "github"]))
    #expect(CommandVocabulary.expand(["auth", "logout", "claude"]) == .expanded(["login", "logout", "claude"]))
    #expect(CommandVocabulary.expand(["auth", "status"]) == .expanded(["login", "check"]))
    #expect(CommandVocabulary.expand(["auth", "list"]) == .expanded(["login", "list"]))
    for provider in LoginProvider.all {
        #expect(text.contains(provider.id), "login help missing provider \(provider.id)")
    }
    for needle in ["--stdin", "--resource-profile"] {
        #expect(text.contains(needle), "login help missing \(needle)")
    }
}

@Test func helpText_test_documentsDenyExitCode() {
    let text = HelpDispatch.text(.test, palette: colorOffPalette, all: true)
    #expect(text.contains("Exit codes"))
    #expect(text.contains("Deny"))
    #expect(text.contains("1"))
}

@Test func helpText_testAndExplain_documentObserveMode() {
    for topic in [HelpTopic.test, .explain] {
        let text = HelpDispatch.text(topic, palette: colorOffPalette, all: true)
        #expect(text.contains("Observe mode"), "\(topic) help missing observe mode")
        #expect(text.contains("would ask"), "\(topic) help missing the would-be ask")
        let flowed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(
            flowed.contains("or block (a pinned deny, or an evaluation it could not finish)"),
            "\(topic) help missing the would-be block"
        )
    }
}

@Test func helpTopic_operator() {
    #expect(HelpDispatch.topic(arguments: ["operator", "--help"]) == .`operator`)
    #expect(HelpDispatch.topic(arguments: ["help", "operator"]) == .`operator`)
    #expect(HelpDispatch.topic(arguments: ["operator", "propose", "--help"]) == .`operator`)
}

@Test func helpText_scopesPlatformByFeature() {
    let root = HelpDispatch.text(.root, palette: colorOffPalette)
    // Round two (Chris, 2026-12-11): a Mac doesn't need telling the box
    // is macOS only; everywhere else the root still says so.
    #if os(macOS)
    #expect(root.contains("each in its own box, signed in"))
    #else
    #expect(root.contains("macOS only"), "root must scope contained runtime to macOS")
    #endif
    let opencode = HelpDispatch.text(.opencode, palette: colorOffPalette)
    #expect(opencode.contains("macOS-only") || opencode.contains("macOS only"))
    #expect(opencode.contains("Hook guard"))
    #expect(opencode.contains("Linux"))
    let workspace = HelpDispatch.text(.workspace, palette: colorOffPalette)
    #expect(workspace.contains("macOS-only") || workspace.contains("macOS only"))
    #expect(workspace.contains("Hook guard"))
    #expect(workspace.contains("docs/security/runtime-boundary.md"))
    let hook = HelpDispatch.text(.hook, palette: colorOffPalette)
    #expect(hook.contains("works on Linux"))
    #expect(hook.contains("macOS-only") || hook.contains("macOS only"))
}
