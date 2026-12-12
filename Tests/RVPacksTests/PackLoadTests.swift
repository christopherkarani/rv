import Foundation
import Testing
import RVDomain
@testable import RVPacks

let expectedGitSafe = [
    "checkout-new-branch", "checkout-orphan", "restore-staged-long",
    "restore-staged-short", "clean-dry-run-short", "clean-dry-run-long",
]
let expectedGitDestructive = [
    "git-alias-semantic-unverified", "branch-dynamic-token", "checkout-discard",
    "checkout-ref-discard", "restore-worktree", "restore-worktree-explicit",
    "reset-hard", "reset-merge", "clean-force", "push-force-long",
    "push-force-short", "branch-force-delete", "stash-drop", "stash-clear",
]
let expectedFilesystemSafe = [
    "rm-rf-tmp", "rm-fr-tmp", "rm-rf-var-tmp", "rm-fr-var-tmp", "rm-r-f-tmp",
    "rm-f-r-tmp", "rm-r-f-var-tmp", "rm-f-r-var-tmp", "rm-recursive-force-tmp",
    "rm-force-recursive-tmp", "rm-recursive-force-var-tmp", "rm-force-recursive-var-tmp",
    "find-delete-tmp", "find-delete-var-tmp", "unlink-tmp", "unlink-var-tmp",
    "unlink-help", "truncate-help", "truncate-grow", "truncate-tmp",
    "truncate-var-tmp", "shred-help", "shred-tmp", "shred-var-tmp",
    "tar-remove-files-tmp", "tar-remove-files-var-tmp", "dd-tmp", "dd-var-tmp",
    "dd-help", "mv-tmp", "mv-var-tmp", "mv-help", "mv-to-trash",
]
let expectedFilesystemDestructive = [
    "sed-exec-unverified", "cp-sensitive-then-delete",
    "ln-symlink-sensitive-then-delete", "rsync-sensitive-then-delete",
    "rm-rf-root-home", "rm-r-f-separate-root-home", "rm-recursive-force-root-home",
    "rm-rf-general", "rm-glob-home", "rm-r-f-separate", "rm-recursive-force-long",
    "find-delete-root-home", "find-delete-general", "unlink-root-home",
    "unlink-general", "truncate-zero-root-home", "truncate-zero-general",
    "shred-root-home", "shred-general", "tar-remove-files-root-home",
    "tar-remove-files-general", "dd-overwrite-root-home", "dd-overwrite-general",
    "mv-sensitive-source-root-home", "mv-dynamic-path",
    "redirect-truncate-root-home", "redirect-truncate-dynamic-path", "fork-bomb",
]

@Test func packLoad_decodesDayOneNameSets() throws {
    let packs = try PackRegistry.loadDayOne()
    #expect(packs.map(\.id.rawValue) == dayOnePackIDs.map(\.rawValue))
    let git = try #require(packs.first(where: { $0.id == .coreGit }))
    let filesystem = try #require(packs.first(where: { $0.id == .coreFilesystem }))
    #expect(packs.contains { $0.id == .systemDisk })
    #expect(git.safe.map(\.name) == expectedGitSafe)
    #expect(git.destructive.map(\.name) == expectedGitDestructive)
    #expect(filesystem.safe.map(\.name) == expectedFilesystemSafe)
    #expect(filesystem.destructive.map(\.name) == expectedFilesystemDestructive)
    #expect(git.destructive.contains { $0.name == "reset-hard" && $0.severity == .critical })
    #expect(git.destructive.contains { $0.name == "stash-drop" && $0.severity == .medium })
}

@Test func packLoad_rmRfRootHomeExplanationIsPlainProse() throws {
    let filesystem = try PackRegistry.loadDocument(.coreFilesystem)
    let rule = try #require(filesystem.destructive.first(where: { $0.name == "rm-rf-root-home" }))
    let explanation = try #require(rule.explanation)
    #expect(explanation.contains("\n"))
    #expect(!explanation.contains("\\n"))
    #expect(!explanation.contains("\\ "))
    #expect(explanation.split(separator: "\n").contains(where: { $0.hasPrefix("- ") }))
}

@Test func packLoad_allExplanationsArePlainProse() throws {
    let documents = try PackRegistry.loadAllDocuments()
    for document in documents {
        for rule in document.destructive {
            guard let explanation = rule.explanation else { continue }
            #expect(
                !explanation.contains("\\n"),
                "\(document.id.rawValue):\(rule.name) stores a literal backslash-n"
            )
            #expect(
                !explanation.contains("\\ "),
                "\(document.id.rawValue):\(rule.name) stores a backslash-space wrap marker"
            )
        }
    }
}

@Test func packLoad_coreStillDefaultOn() throws {
    let git = try PackRegistry.loadDocument(.coreGit)
    let filesystem = try PackRegistry.loadDocument(.coreFilesystem)
    #expect(git.enabledByDefault)
    #expect(filesystem.enabledByDefault)
    let disk = try PackRegistry.loadDocument(.systemDisk)
    #expect(disk.enabledByDefault)
}

@Test func packLoad_decodesRuleGuidanceBesideEachRule() throws {
    let git = try PackRegistry.loadDocument(.coreGit)
    #expect(git.guidance.map(\.ruleID.pattern) == expectedGitDestructive)
    let resetHard = try #require(git.guidance(forRule: "reset-hard"))
    #expect(resetHard.ruleID == RuleID(pack: .coreGit, pattern: "reset-hard"))
    #expect(resetHard.saferCommand == "git stash")
    #expect(resetHard.harm == "throws away changes you haven't committed")
    #expect(resetHard.saferNote == "sets them aside; git stash pop brings them back")
    #expect(resetHard.examples.stop.contains("git reset --hard"))
    #expect(resetHard.examples.allow.isEmpty == false)
    #expect(git.guidance(forRule: "push-force-long")?.saferCommand == nil)
    #expect(git.guidance(forRule: "no-such-rule") == nil)
}

@Test func packLoad_ruleGuidanceIsOptionalInPackJSON() throws {
    let json = """
    {"schema_version": 1, "id": "test.min", "name": "Min", "description": "d",
     "keywords": ["x"],
     "destructive_patterns": [{"name": "boom", "pattern": "x boom", "severity": "high", "description": "d"}]}
    """
    let document = try PackJSON.decodeDocument(Data(json.utf8))
    #expect(document.guidance == [RuleGuidance(ruleID: RuleID(pack: document.id, pattern: "boom"))])
}

@Test func packLoad_ruleGuidanceCatalogFindsADenyRuleID() throws {
    let catalog = try PackRegistry.loadRuleGuidance()
    let clean = try #require(catalog[RuleID(pack: .coreGit, pattern: "clean-force")])
    #expect(clean.saferCommand == "git clean -n")
    #expect(catalog[RuleID(pack: .coreGit, pattern: "no-such-rule")] == nil)
}

@Test func packLoad_blankSaferCommandDecodesAsNone() throws {
    let json = """
    {"schema_version": 1, "id": "test.min", "name": "Min", "description": "d",
     "keywords": ["x"],
     "destructive_patterns": [{"name": "boom", "pattern": "x boom", "severity": "high", "description": "d",
       "safer_command": "  ", "who_acts": "", "examples": {"stop": ["x boom"]}}]}
    """
    let guidance = try #require(PackJSON.decodeDocument(Data(json.utf8)).guidance(forRule: "boom"))
    #expect(guidance.saferCommand == nil)
    #expect(guidance.whoActs == nil)
    #expect(guidance.examples == RuleExamples(stop: ["x boom"]))
}

@Test func packLoad_unknownExamplesKeyFailsTheLoad() {
    let json = """
    {"schema_version": 1, "id": "test.min", "name": "Min", "description": "d",
     "keywords": ["x"],
     "destructive_patterns": [{"name": "boom", "pattern": "x boom", "severity": "high", "description": "d",
       "examples": {"stop": ["x boom"], "allowed": ["x"]}}]}
    """
    #expect(throws: DecodingError.self) { try PackJSON.decodeDocument(Data(json.utf8)) }
}

@Test func packLoad_decodesWhoActs() throws {
    let git = try PackRegistry.loadDocument(.coreGit)
    let push = try #require(git.guidance(forRule: "push-force-long"))
    #expect(push.saferCommand == nil)
    #expect(push.whoActs?.isEmpty == false)
}
