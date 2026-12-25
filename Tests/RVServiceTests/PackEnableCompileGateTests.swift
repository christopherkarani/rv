import Testing
import RVDomain
import RVEngine
@testable import RVService

private struct RejectingEngine: PatternEngine {
    func compile(_ pattern: String) throws(PatternCompileError) -> String {
        throw PatternCompileError.invalidPattern(name: pattern, message: "reject")
    }

    func matches(_ compiled: String, in text: String) -> Bool { false }

    func firstMatch(_ compiled: String, in text: String) -> Range<String.Index>? { nil }
}

/// Refuses the broken pattern and takes every other one.
private struct RejectingOneEngine: PatternEngine {
    let broken: String

    func compile(_ pattern: String) throws(PatternCompileError) -> String {
        guard pattern != broken else {
            throw PatternCompileError.invalidPattern(name: pattern, message: "reject")
        }
        return pattern
    }

    func matches(_ compiled: String, in text: String) -> Bool { false }
    func firstMatch(_ compiled: String, in text: String) -> Range<String.Index>? { nil }
}

@Test func enableCompileGate_rejectsUncompilableCritical() {
    let pack = PackSnapshot(
        id: PackID(unchecked: "database.sqlite"),
        name: "SQLite",
        description: "test",
        keywords: ["drop"],
        safe: [],
        destructive: [
            DestructiveRule(
                name: "drop-table",
                pattern: "(?P<bad>",
                severity: .critical,
                reason: "drops a table",
                explanation: nil
            ),
        ]
    )
    let ruleID = PackEnableCompileGate.firstUncompilableBlockingRule(
        in: [pack],
        using: RejectingEngine()
    )
    #expect(ruleID?.rawValue == "database.sqlite:drop-table")
}

@Test func enableCompileGate_allowsMediumMissAndCompilableCritical() {
    let pack = PackSnapshot(
        id: PackID(unchecked: "database.sqlite"),
        name: "SQLite",
        description: "test",
        keywords: ["drop"],
        safe: [],
        destructive: [
            DestructiveRule(
                name: "medium-miss",
                pattern: "(?P<bad>",
                severity: .medium,
                reason: "noise",
                explanation: nil
            ),
            DestructiveRule(
                name: "drop-table",
                pattern: "DROP TABLE",
                severity: .critical,
                reason: "drops a table",
                explanation: nil
            ),
        ]
    )
    let ruleID = PackEnableCompileGate.firstUncompilableBlockingRule(
        in: [pack],
        using: RejectingOneEngine(broken: "(?P<bad>")
    )
    #expect(ruleID == nil)
}

@Test func enableCompileGate_bundledDatabaseSqliteBlockingPatternsCompile() throws {
    let packID = try #require(PackID(validating: "database.sqlite"))
    try PackEnableCompileGate.assertBlockingPatternsCompile(packIDs: [packID])
}
