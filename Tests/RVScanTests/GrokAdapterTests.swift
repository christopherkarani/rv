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
