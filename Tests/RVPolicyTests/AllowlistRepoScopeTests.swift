import Foundation
import Testing
import RVDomain
@testable import RVPolicy

/// A repo-scoped exact-command exception (`rv unlock CODE --always`): it
/// lets that command run in the repo folder and below, nowhere else, and
/// never without a working directory.
@Suite("Allowlist repo scope")
struct AllowlistRepoScopeTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    static let command = "rm -rf /opt/cache/pnpm"
    static let rule = RuleID(pack: .coreFilesystem, pattern: "rm-rf-general")

    func entry(repo: String?) -> AllowlistEntry {
        AllowlistEntry(
            selector: .exactCommand(MatchingView(Self.command)), reason: "always", addedAt: now,
            maskedPayloadDigest: maskedPayloadContentDigest([]), invocationDigest: maskedPayloadContentDigest([]),
            repo: repo)
    }

    func gate(_ view: String, cwd: String?, entries: [AllowlistEntry]) -> PolicyOverride {
        let deny = EvaluationResult(
            outcome: .deny(Deny(ruleID: Self.rule, reason: "x"), matched: nil), matchingView: MatchingView(view))
        return PolicyGate.decision(
            for: deny, cwd: cwd.map { wd($0) }, allowlist: AllowlistSnapshot(entries: entries), grant: .none, now: now,
            maskedSegments: [], invocationPrefix: []
        ).override
    }

    @Test func holdsInTheRepoAndBelowOnly() {
        let scoped = [entry(repo: "/Users/c/code/app")]
        #expect(gate(Self.command, cwd: "/Users/c/code/app", entries: scoped) == .allowlist)
        #expect(gate(Self.command, cwd: "/Users/c/code/app/src/lib", entries: scoped) == .allowlist)
        #expect(gate(Self.command, cwd: "/Users/c/code/app/../app/src", entries: scoped) == .allowlist)
        #expect(gate(Self.command, cwd: "/Users/c/code/other", entries: scoped) == .none)
        #expect(gate(Self.command, cwd: "/Users/c/code/app2", entries: scoped) == .none)
        #expect(gate(Self.command, cwd: "/Users/c/code", entries: scoped) == .none)
        #expect(gate(Self.command, cwd: "/Users/c/code/app/../other", entries: scoped) == .none)
        #expect(gate(Self.command, cwd: nil, entries: scoped) == .none)
        // Same words only: another flag or path still stops.
        #expect(gate("rm -rfv /opt/cache/pnpm", cwd: "/Users/c/code/app", entries: scoped) == .none)
        #expect(gate("rm -rf /opt/cache/npm", cwd: "/Users/c/code/app", entries: scoped) == .none)
        // An unscoped entry still holds everywhere, as before.
        #expect(gate(Self.command, cwd: "/Users/c/code/other", entries: [entry(repo: nil)]) == .allowlist)
    }

    @Test func aPinnedRuleIgnoresAScopedEntry() {
        let pinned = EvaluationResult(
            outcome: .deny(Deny(ruleID: RuleID(pack: .coreSecrets, pattern: "x"), reason: "x"), matched: nil),
            matchingView: MatchingView(Self.command))
        let decision = PolicyGate.decision(
            for: pinned, cwd: wd("/Users/c/code/app"),
            allowlist: AllowlistSnapshot(entries: [entry(repo: "/Users/c/code/app")]), grant: .none, now: now,
            maskedSegments: [], invocationPrefix: [])
        #expect(decision.override == .none)
    }

    @Test func tomlKeepsTheRepo() throws {
        let entries = [entry(repo: "/Users/c/code/app"), entry(repo: nil)]
        let text = AllowlistTOML.render(entries)
        #expect(text.contains("repo = \"/Users/c/code/app\""))
        let parsed = try AllowlistTOML.parse(text)
        #expect(parsed.map(\.repo) == ["/Users/c/code/app", nil])
    }

    @Test func tomlRefusesABadRepo() {
        #expect(throws: AllowlistParseError.invalidRepo("code/app")) {
            try AllowlistTOML.parse("[[allow]]\nexact_command = \"ls\"\nrepo = \"code/app\"\nreason = \"r\"\n")
        }
        #expect(throws: AllowlistParseError.invalidRepo("/")) {
            try AllowlistTOML.parse("[[allow]]\nexact_command = \"ls\"\nrepo = \"/\"\nreason = \"r\"\n")
        }
        #expect(throws: AllowlistParseError.invalidRepo("a")) {
            try AllowlistTOML.parse("[[allow]]\nrule = \"core.git:reset-hard\"\nrepo = \"a\"\nreason = \"r\"\n")
        }
    }

    /// `rv protect git allow "git push --force"`: a rule, one project
    /// (Chris, 22 Dec 2026).
    @Test func aRuleEntryKeepsItsRepo() throws {
        let text = "[[allow]]\nrule = \"core.git:reset-hard\"\nrepo = \"/r/one\"\nreason = \"r\"\n"
        let entry = try #require(try AllowlistTOML.parse(text).first)
        #expect(entry.repo == "/r/one")
        #expect(entry.holds(in: WorkingDirectory(validating: "/r/one/src")))
        #expect(entry.holds(in: WorkingDirectory(validating: "/r/onetwo")) == false)
        #expect(entry.holds(in: nil) == false)
        #expect(try AllowlistTOML.parse(AllowlistTOML.render([entry])).first?.repo == "/r/one")
    }

    @Test func pinExactKeepsAnotherReposEntry() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rv-scope-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AllowlistStore(baseDirectory: dir)
        #expect(try store.pinExact(entry(repo: "/r/one")) { _ in true })
        #expect(try store.pinExact(entry(repo: "/r/two")) { _ in true })
        #expect(try store.pinExact(entry(repo: "/r/two")) { _ in true })
        guard case .ok(let entries) = store.loadForValidate(workspacePath: nil) else {
            Issue.record("the allowlist must read back")
            return
        }
        #expect(entries.map(\.repo) == ["/r/one", "/r/two"])
    }

    @Test func theRepoIsTheNearestGitFolderButNeverHomeOrRoot() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("rv-scope-home-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: home) }
        for folder in ["code/app/.git", "code/app/src/deep", "code/wt", "loose"] {
            try fm.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        // A worktree's `.git` is a file.
        try Data("gitdir: /elsewhere\n".utf8).write(to: home.appendingPathComponent("code/wt/.git"))
        let h = home.path
        #expect(AlwaysAllowScope.repositoryRoot(of: wd(h + "/code/app/src/deep"), home: h) == h + "/code/app")
        #expect(AlwaysAllowScope.repositoryRoot(of: wd(h + "/code/app"), home: h) == h + "/code/app")
        #expect(AlwaysAllowScope.repositoryRoot(of: wd(h + "/code/wt"), home: h) == h + "/code/wt")
        #expect(AlwaysAllowScope.repositoryRoot(of: wd(h + "/loose"), home: h) == nil)
        // A home folder that is itself a repo (dotfiles) is not "this repo".
        try fm.createDirectory(at: home.appendingPathComponent(".git"), withIntermediateDirectories: true)
        #expect(AlwaysAllowScope.repositoryRoot(of: wd(h + "/loose"), home: h) == nil)
        #expect(AlwaysAllowScope.repositoryRoot(of: wd(h + "/code/app/src"), home: h) == h + "/code/app")
        #expect(AlwaysAllowScope.shown(h + "/code/app", home: h) == "~/code/app")
        #expect(AlwaysAllowScope.shown("/srv/app", home: h) == "/srv/app")
    }

    @Test func thePromptNamesTheRepoAndTheWholeCommand() {
        let text = AllowOncePromptText.alwaysReason(
            command: Self.command, cwd: wd("/Users/c/code/app/src"), repo: "/Users/c/code/app", ruleID: Self.rule,
            code: "9b2e41")
        #expect(text == "always allow \"rm -rf /opt/cache/pnpm\" in the repo /Users/c/code/app "
            + "(stopped in /Users/c/code/app/src, rule core.filesystem:rm-rf-general, code 9b2e41)")
        #expect(AllowOncePromptText.alwaysReason(
            command: String(repeating: "x", count: 400), cwd: wd("/a"), repo: "/a", ruleID: nil) == nil)
    }
}
