import Testing

@testable import RVDomain

/// The line `rv log` and rv term print under a stopped command.
@Suite("Rule words")
struct RuleWordsTests {
    @Test(arguments: [
        ("core.git:push-force-long", "force-pushing"),
        ("core.git:push-force-short", "force-pushing"),
        ("strict_git:push-force-any", "force-pushing"),
        ("core.git:clean-force", "deleting untracked files"),
        ("core.git:branch-force-delete", "deleting or resetting a branch"),
        ("containers.docker:rm-force", "removing containers"),
        ("containers.podman:rmi-force", "removing images"),
        ("containers.compose:rm-volumes", "removing containers and their data"),
        ("core.filesystem:rm-rf-general", "deleting files"),
        ("core.git:reset-hard", "rewriting git history"),
    ])
    func sayWhatTheCommandDoes(rule: String, expected: String) {
        #expect(RuleWords.words(rule: rule) == expected)
    }
}
