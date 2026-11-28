import Foundation
import Testing
import RVDomain
@testable import RVPolicy

/// Exact-command allowlist entries limited to one repo (`workspace`):
/// matched only from a resolved cwd inside the root; unscoped entries and
/// old files behave as before.
@Suite("Allowlist workspace scope")
struct AllowlistWorkspaceTests {
    static let now = Date(timeIntervalSince1970: 1_700_000_000)

    static func deny(_ command: String) -> EvaluationResult {
        EvaluationResult(
            outcome: .deny(Deny(ruleID: RuleID(pack: .coreGit, pattern: "clean-force"), reason: "r"), matched: nil),
            matchingView: MatchingView(command))
    }

    static func entry(_ command: String, workspace: String?) -> AllowlistEntry {
        AllowlistEntry(selector: .exactCommand(MatchingView(command)), reason: "r", addedAt: now, workspace: workspace)
    }

    static func gate(_ entry: AllowlistEntry, canonicalCwd: String?) -> PolicyOverride {
        PolicyGate.decision(
            for: deny("git clean -fd"), cwd: wd(canonicalCwd ?? "/tmp/x"),
            allowlist: AllowlistSnapshot(entries: [entry]), grant: .none, now: now, canonicalCwd: canonicalCwd
        ).override
    }

    @Test func aScopedEntryMatchesInsideTheRepoOnly() {
        let scoped = Self.entry("git clean -fd", workspace: "/a/app")
        #expect(Self.gate(scoped, canonicalCwd: "/a/app") == .allowlist)
        #expect(Self.gate(scoped, canonicalCwd: "/a/app/src/deep") == .allowlist)
        #expect(Self.gate(scoped, canonicalCwd: "/a") == .none)
        #expect(Self.gate(scoped, canonicalCwd: "/b/app") == .none)
    }

    @Test func aSiblingWithTheSamePrefixDoesNotMatch() {
        let scoped = Self.entry("git clean -fd", workspace: "/a/app")
        #expect(Self.gate(scoped, canonicalCwd: "/a/app2") == .none)
        #expect(Self.gate(scoped, canonicalCwd: "/a/app-old/src") == .none)
    }

    @Test func anUnresolvedCwdNeverMatchesAScopedEntry() {
        #expect(Self.gate(Self.entry("git clean -fd", workspace: "/a/app"), canonicalCwd: nil) == .none)
        #expect(AllowlistWorkspace.canonical("/no/such/folder/\(UUID().uuidString)") == nil)
        #expect(AllowlistWorkspace.canonical("relative/path") == nil)
    }

    @Test func unscopedEntriesBehaveAsBefore() {
        let unscoped = Self.entry("git clean -fd", workspace: nil)
        #expect(Self.gate(unscoped, canonicalCwd: nil) == .allowlist)
        #expect(Self.gate(unscoped, canonicalCwd: "/anywhere") == .allowlist)
        #expect(AllowlistWorkspace.contains(nil, canonicalCwd: nil))
    }

    /// A cwd reached through a symlink resolves before matching, both ways:
    /// a link into the repo matches, a link out of it does not.
    @Test func aSymlinkedCwdResolvesBeforeMatching() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rv-ws-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let repo = base.appendingPathComponent("app")
        let other = base.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("src"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let intoRepo = base.appendingPathComponent("into")
        try FileManager.default.createSymbolicLink(at: intoRepo, withDestinationURL: repo.appendingPathComponent("src"))
        let outOfRepo = repo.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: outOfRepo, withDestinationURL: other)
        let root = try #require(AllowlistWorkspace.canonical(repo.path))
        let scoped = Self.entry("git clean -fd", workspace: root)
        #expect(Self.gate(scoped, canonicalCwd: AllowlistWorkspace.canonical(intoRepo.path)) == .allowlist)
        #expect(Self.gate(scoped, canonicalCwd: AllowlistWorkspace.canonical(outOfRepo.path)) == .none)
    }

    @Test func tomlRoundTripsTheScopeAndOldFilesStillParse() throws {
        let scoped = Self.entry("git clean -fd", workspace: "/a/app")
        let text = AllowlistTOML.render([scoped, Self.entry("git status", workspace: nil)])
        #expect(text.contains(#"workspace = "/a/app""#))
        let parsed = try AllowlistTOML.parse(text)
        #expect(parsed.map(\.workspace) == ["/a/app", nil])
        let old = """
            [[allow]]
            exact_command = "git clean -fd"
            reason = "r"
            added_at = "2023-11-14T22:13:20Z"
            """
        let oldEntry = try #require(try AllowlistTOML.parse(old).first)
        #expect(oldEntry.workspace == nil)
        #expect(AllowlistTOML.render([oldEntry]).contains("workspace") == false)
    }

    @Test func aScopeThatIsNotCanonicalOrOnARuleIsRefused() {
        for bad in ["/", "relative", "/a/../b", "/a/./b", "/a/", "/a//b", "/Users", "/home", "/tmp", "/var", "/opt", "/usr"] {
            let text = "[[allow]]\nexact_command = \"git clean -fd\"\nworkspace = \"\(bad)\"\nreason = \"r\"\n"
            #expect(throws: AllowlistParseError.self) { try AllowlistTOML.parse(text) }
        }
        let rule = "[[allow]]\nrule = \"core.git:clean-force\"\nworkspace = \"/a/app\"\nreason = \"r\"\n"
        #expect(throws: AllowlistParseError.self) { try AllowlistTOML.parse(rule) }
    }

    /// An rv from before `workspace` meets the key as unknown: the whole
    /// file is invalid, and evaluate reads an invalid allowlist as no
    /// exceptions at all. Shown here with a key today's rv does not know.
    @Test func aFileWithAKeyThisRvDoesNotKnowGivesNoExceptions() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rv-al-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = AllowlistStore(baseDirectory: base)
        let text = "[[allow]]\nexact_command = \"git clean -fd\"\nreason = \"r\"\n\n"
            + "[[allow]]\nexact_command = \"git status\"\nfrom_the_future = \"/a/app\"\nreason = \"r\"\n"
        try FileManager.default.createDirectory(at: store.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: store.fileURL)
        #expect(store.loadUserSnapshot(workspacePath: nil, now: Self.now).entries.isEmpty)
    }

    /// The proposal carries the scope on the wire and in its hash; an
    /// unscoped one encodes and hashes exactly as before.
    @Test func theProposalRoundTripsAndUnscopedIsUnchanged() throws {
        let scoped = PolicyLoosen.allowCommand(command: "git clean -fd", reason: "r", workspace: "/a/app")
        let data = try JSONEncoder().encode(scoped)
        #expect(try JSONDecoder().decode(PolicyLoosen.self, from: data) == scoped)
        #expect(scoped.canonicalFields == ["allowCommand", "git clean -fd", "r", "/a/app"])
        #expect(scoped.looser.contains("in /a/app"))
        let unscoped = PolicyLoosen.allowCommand(command: "git clean -fd", reason: "r")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(unscoped), as: UTF8.self)
            == #"{"command":"git clean -fd","kind":"allowCommand","reason":"r"}"#)
        #expect(unscoped.canonicalFields == ["allowCommand", "git clean -fd", "r"])
        #expect(unscoped.looser == #"the exact command "git clean -fd" is allowed (an allowlist exception)"#)
        let old = Data(#"{"kind":"allowCommand","command":"git clean -fd","reason":"r"}"#.utf8)
        #expect(try JSONDecoder().decode(PolicyLoosen.self, from: old) == unscoped)
        #expect(PolicyLoosen.allowCommand(command: "x", reason: "r", workspace: "/").problem != nil)
        #expect(PolicyLoosen.allowCommand(command: "x", reason: "r", workspace: "/Users").problem != nil)
        #expect(PolicyLoosen.allowCommand(command: "x", reason: "r", workspace: "/a/../b").problem != nil)
        let extra = Data(#"{"kind":"allowCommand","command":"x","reason":"r","workspace":"/a","bogus":1}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(PolicyLoosen.self, from: extra) }
    }
}
