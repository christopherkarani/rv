import Foundation
import Testing
import RVDomain
@testable import RVScan

@Test func grokAdapter_hostAndRoots() throws {
    let adapter = GrokStoreAdapter()
    #expect(adapter.host == .grok)
    let home = try #require(ScanHome(validating: "/tmp/rv-scan-grok-home"))
    let roots = adapter.roots(home: home)
    #expect(roots.count == 1)
    #expect(roots[0].path.hasSuffix("/.grok/sessions"))
}

@Test func grokAdapter_extractsShellToolCallCommand() throws {
    let adapter = GrokStoreAdapter()
    let fixture = try fixtureURL("grok/chat_history.jsonl")
    #expect(adapter.recognizes(fileURL: fixture))
    let data = try Data(contentsOf: fixture)
    let fileURL = URL(fileURLWithPath: "/tmp/sess-grok-1/chat_history.jsonl")
    let events = try adapter.extract(fileURL: fileURL, data: data)
    #expect(events.map(\.command.rawValue) == ["git reset --hard", "git status"])
    #expect(events.allSatisfy { $0.host == .grok })
    #expect(events.allSatisfy { $0.sessionID == SessionID(validating: "sess-grok-1") })
    // No `.grok/sessions/<cwd>/` layout — recovery would guess. Leave nil.
    #expect(events.allSatisfy { $0.workingDirectory == nil })
}

@Test func grokAdapter_percentEncodedAbsoluteSlug_fillsWorkingDirectory() throws {
    let adapter = GrokStoreAdapter()
    let data = try Data(contentsOf: fixtureURL("grok/chat_history.jsonl"))
    let fileURL = URL(fileURLWithPath: "/tmp/rv-scan-grok-home")
        .appendingPathComponent(".grok/sessions/%2Ftmp%2Frv-ws/sess-enc/chat_history.jsonl")
    let events = try adapter.extract(fileURL: fileURL, data: data)
    #expect(events.isEmpty == false)
    #expect(events.allSatisfy { $0.sessionID == SessionID(validating: "sess-enc") })
    #expect(events.allSatisfy { $0.workingDirectory?.rawValue == "/tmp/rv-ws" })
}

@Test func grokAdapter_ambiguousRelativeSlug_leavesWorkingDirectoryNil() throws {
    let adapter = GrokStoreAdapter()
    let data = try Data(contentsOf: fixtureURL("grok/chat_history.jsonl"))
    let fileURL = URL(fileURLWithPath: "/tmp/rv-scan-grok-home")
        .appendingPathComponent(".grok/sessions/my-project/sess-rel/chat_history.jsonl")
    let events = try adapter.extract(fileURL: fileURL, data: data)
    #expect(events.isEmpty == false)
    #expect(events.allSatisfy { $0.sessionID == SessionID(validating: "sess-rel") })
    // Relative layout slug is not a filesystem path without live I/O. Do not guess.
    #expect(events.allSatisfy { $0.workingDirectory == nil })
}

@Test func grokAdapter_emptyOrUnreadableThrows() throws {
    let adapter = GrokStoreAdapter()
    let source = URL(fileURLWithPath: "/tmp/sess-grok-1/chat_history.jsonl")
    #expect(throws: ScanStoreError.unreadable(sourcePath: source.path)) {
        _ = try adapter.extract(fileURL: source, data: Data())
    }
    #expect(throws: ScanStoreError.unreadable(sourcePath: source.path)) {
        _ = try adapter.extract(fileURL: source, data: Data([0xFF, 0xFE]))
    }
    #expect(throws: ScanStoreError.unreadable(sourcePath: source.path)) {
        _ = try adapter.extract(fileURL: source, data: Data("not-json\n".utf8))
    }
}

@Test func grokAdapter_recognizesOnlyChatHistory() throws {
    let adapter = GrokStoreAdapter()
    #expect(adapter.recognizes(fileURL: URL(fileURLWithPath: "/x/chat_history.jsonl")))
    #expect(adapter.recognizes(fileURL: URL(fileURLWithPath: "/x/updates.jsonl")) == false)
    #expect(adapter.recognizes(fileURL: URL(fileURLWithPath: "/x/session.jsonl")) == false)
}
