import Foundation
import Testing
import RVDomain
@testable import RVScan

@Test func claudeAdapter_rootsUnderDotClaudeProjects() throws {
    let home = try #require(ScanHome(validating: "/tmp/rv-scan-home-claude"))
    let roots = ClaudeSessionStoreAdapter().roots(home: home)
    #expect(roots.count == 1)
    #expect(roots[0].lastPathComponent == "projects")
    #expect(roots[0].deletingLastPathComponent().lastPathComponent == ".claude")
}

@Test func claudeAdapter_recognizesJsonlOnly() {
    let adapter = ClaudeSessionStoreAdapter()
    #expect(adapter.recognizes(fileURL: URL(fileURLWithPath: "/tmp/a.jsonl")))
    #expect(adapter.recognizes(fileURL: URL(fileURLWithPath: "/tmp/a.JSONL")))
    #expect(adapter.recognizes(fileURL: URL(fileURLWithPath: "/tmp/noise.txt")) == false)
    #expect(adapter.recognizes(fileURL: URL(fileURLWithPath: "/tmp/session.json")) == false)
}

@Test func claudeAdapter_emptyOrUnreadableThrows() throws {
    let adapter = ClaudeSessionStoreAdapter()
    let source = URL(fileURLWithPath: "/tmp/claude-unreadable.jsonl")
    #expect(throws: ScanStoreError.unreadable(sourcePath: source.path)) {
        _ = try adapter.extract(fileURL: source, data: Data())
    }
    #expect(throws: ScanStoreError.unreadable(sourcePath: source.path)) {
        _ = try adapter.extract(fileURL: source, data: Data([0xFF, 0xFE, 0x0A]))
    }
    #expect(throws: ScanStoreError.unreadable(sourcePath: source.path)) {
        _ = try adapter.extract(fileURL: source, data: Data("not-json\n".utf8))
    }
    // Unrecognized files still yield no events without throwing.
    let noise = URL(fileURLWithPath: "/tmp/claude-noise.txt")
    #expect(try adapter.extract(fileURL: noise, data: Data("not-json\n".utf8)).isEmpty)
}

@Test func claudeAdapter_skipsMalformedLinesAndNonShellTools() throws {
    let payload = """
    {"type":"assistant","sessionId":"s","timestamp":"2026-08-20T12:00:01.000Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"1","name":"Bash","input":{"command":"git reset --hard"}}]}}
    not-json
    {"type":"assistant","sessionId":"s","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"x"}}]}}
    {"type":"assistant","sessionId":"s","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":""}}]}}
    {"type":"assistant","sessionId":"s","timestamp":"2026-08-20T12:00:02.000Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"2","name":"Shell","input":{"command":"git clean -fdx"}}]}}
    """
    let url = URL(fileURLWithPath: "/tmp/inline-claude.jsonl")
    let events = try ClaudeSessionStoreAdapter().extract(
        fileURL: url,
        data: Data(payload.utf8)
    )
    #expect(events.map(\.command.rawValue) == ["git reset --hard", "git clean -fdx"])
}
