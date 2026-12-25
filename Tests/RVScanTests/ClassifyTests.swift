import Foundation
import Testing
import RVDomain
@testable import RVScan

@Test func classify_denyResetHard_emitsFindingWithDayOneRuleID() throws {
    let events = [
        ExtractedEvent(
            host: .claude,
            sessionID: SessionID(validating: "s1"),
            sourcePath: "/tmp/fixture/session.jsonl",
            occurredAt: Date(timeIntervalSince1970: 1_700_000_000),
            command: ShellCommand(rawValue: "git reset --hard")
        ),
    ]
    let findings = try ScanClassify().classify(events)

    #expect(findings.count == 1)
    let finding = try #require(findings.first)
    #expect(finding.ruleID.rawValue == "core.git:reset-hard")
    #expect(finding.packID == finding.ruleID.pack)
    #expect(finding.packID == .coreGit)
    #expect(finding.host == .claude)
    #expect(finding.sessionID == SessionID(validating: "s1"))
    #expect(finding.sourcePath == "/tmp/fixture/session.jsonl")
    #expect(finding.count == 1)
    #expect(finding.matchingView.rawValue.contains("git"))
    #expect(finding.matchingView.rawValue.contains("reset"))
}

@Test func classify_semanticOnlyDeny_emitsFinding() throws {
    // Packs allow this (no destructive pattern); the evaluation door's
    // unwrap-limited fail-closed deny must still surface as a finding.
    let events = [
        ExtractedEvent(
            host: .claude,
            sourcePath: "/tmp/fixture/session.jsonl",
            command: ShellCommand(rawValue: #"python3 -c "$CMD""#)
        ),
    ]
    let findings = try ScanClassify().classify(events)

    let finding = try #require(findings.first)
    #expect(findings.count == 1)
    #expect(finding.ruleID == ActionPolicyEngine.Builtin.unwrapLimited.ruleID)
}

@Test func classify_packAllowWrite_emitsNoFindings() throws {
    let events = [
        ExtractedEvent(
            host: .claude,
            sourcePath: "/tmp/fixture/session.jsonl",
            command: ShellCommand(rawValue: "echo hi > file")
        ),
    ]
    let findings = try ScanClassify().classify(events)
    #expect(findings.isEmpty)
}

@Test func classify_packAllowRm_emitsNoFindings() throws {
    let events = [
        ExtractedEvent(
            host: .claude,
            sourcePath: "/tmp/fixture/session.jsonl",
            command: ShellCommand(rawValue: "rm foo")
        ),
    ]
    let findings = try ScanClassify().classify(events)
    #expect(findings.isEmpty)
}

@Test func classify_allowGitStatus_emitsNoFindings() throws {
    let events = [
        ExtractedEvent(
            host: .claude,
            sourcePath: "/tmp/fixture/session.jsonl",
            command: ShellCommand(rawValue: "git status")
        ),
    ]
    let findings = try ScanClassify().classify(events)
    #expect(findings.isEmpty)
}

@Test func classify_sourcesDoNotImportPolicyOrHistory() throws {
    let classifyRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Sources/RVScan/Classify", isDirectory: true)
    let files = try FileManager.default.contentsOfDirectory(
        at: classifyRoot,
        includingPropertiesForKeys: nil
    ).filter { $0.pathExtension == "swift" }
    #expect(files.isEmpty == false)
    for file in files {
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("import RVPolicy") == false)
        #expect(text.contains("import RVHistory") == false)
        #expect(text.contains("import RVService") == false)
        #expect(text.contains("FilesystemLiveProbe") == false)
        #expect(text.contains("GitLiveProbe") == false)
        #expect(text.contains("FileManager.default") == false)
        #expect(text.contains("gitProbe: { _ in .unprobed }"))
        #expect(text.contains("AllowOnce") == false)
        #expect(text.contains("GatedEvaluate") == false)
        #expect(text.contains("PolicyGate") == false)
    }
}

@Test func classify_rejectsEnabledPacksThatCannotWarmCore() {
    #expect(throws: ScanClassifyError.packsUnavailable) {
        try ScanClassify(enabledPacks: [PackID(unchecked: "no.such.pack")])
    }
}

@Test func classify_defaultsToDayOnePacks() throws {
    let classify = try ScanClassify()
    #expect(classify.enabledPacks == dayOnePackIDs)
}

@Test func classify_packAllowForceWithLeaseNoRefspec_emitsNoFindings() throws {
    let cwd = try #require(WorkingDirectory(validating: "/tmp/rv-scan-ws"))
    let events = [
        ExtractedEvent(
            host: .claude,
            sourcePath: "/tmp/fixture/session.jsonl",
            command: ShellCommand(rawValue: "git push --force-with-lease"),
            workingDirectory: cwd
        ),
    ]
    let findings = try ScanClassify().classify(events)
    #expect(findings.isEmpty)
}

@Test func classify_nilWorkingDirectory_envChdirProtectedPath_stillDenies() throws {
    let events = [
        ExtractedEvent(
            host: .claude,
            sourcePath: "/tmp/fixture/session.jsonl",
            command: ShellCommand(rawValue: "env -C /tmp/.ssh rm config"),
            workingDirectory: nil
        ),
    ]
    let findings = try ScanClassify().classify(events)
    let finding = try #require(findings.first)
    #expect(findings.count == 1)
    #expect(finding.ruleID == ActionPolicyEngine.Builtin.protectedPath.ruleID)
}

@Test func classify_workingDirectory_packAllowWrite_isUnresolvedPath() throws {
    let cwd = try #require(WorkingDirectory(validating: "/tmp/rv-scan-ws"))
    let events = [
        ExtractedEvent(
            host: .grok,
            sourcePath: "/tmp/fixture/chat_history.jsonl",
            command: ShellCommand(rawValue: "echo hi > file"),
            workingDirectory: cwd
        ),
    ]
    let findings = try ScanClassify().classify(events)
    let finding = try #require(findings.first)
    #expect(findings.count == 1)
    #expect(finding.ruleID == ActionPolicyEngine.Builtin.unresolvedFilesystem.ruleID)
}

@Test func classify_workingDirectory_protectedPathLexicalHit_stillDenies() throws {
    let cwd = try #require(WorkingDirectory(validating: "/tmp/.ssh"))
    let events = [
        ExtractedEvent(
            host: .claude,
            sourcePath: "/tmp/fixture/session.jsonl",
            command: ShellCommand(rawValue: "rm config"),
            workingDirectory: cwd
        ),
    ]
    let findings = try ScanClassify().classify(events)
    let finding = try #require(findings.first)
    #expect(findings.count == 1)
    #expect(finding.ruleID == ActionPolicyEngine.Builtin.protectedPath.ruleID)
}

@Test func classify_codexNestedWorkdir_rmConfig_isUnresolvedNotProtected() throws {
    let payload = """
    {"session_id":"s","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"rm config","workdir":"/tmp"},"cwd":"/tmp/.ssh"}
    """
    let events = try CodexStoreAdapter().extract(
        fileURL: URL(fileURLWithPath: "/tmp/inline-codex-nested-cwd.jsonl"),
        data: Data(payload.utf8)
    )
    let findings = try ScanClassify().classify(events)
    let finding = try #require(findings.first)
    #expect(findings.count == 1)
    #expect(finding.ruleID == ActionPolicyEngine.Builtin.unresolvedFilesystem.ruleID)
    #expect(finding.ruleID != ActionPolicyEngine.Builtin.protectedPath.ruleID)
}

@Test func classify_workingDirectory_envChdirDotDot_doesNotKeepStoreProtectedPath() throws {
    let cwd = try #require(WorkingDirectory(validating: "/tmp/.ssh"))
    let events = [
        ExtractedEvent(
            host: .claude,
            sourcePath: "/tmp/fixture/session.jsonl",
            command: ShellCommand(rawValue: "env -C .. rm config"),
            workingDirectory: cwd
        ),
    ]
    let findings = try ScanClassify().classify(events)
    let finding = try #require(findings.first)
    #expect(findings.count == 1)
    #expect(finding.ruleID == ActionPolicyEngine.Builtin.unresolvedFilesystem.ruleID)
    #expect(finding.ruleID != ActionPolicyEngine.Builtin.protectedPath.ruleID)
}
