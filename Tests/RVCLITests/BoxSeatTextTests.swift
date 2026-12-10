import Foundation
import RVIsolation
import Testing
@testable import RVCLI

/// `rv box list` and the start of a second agent in a shared box.
@Suite("Shared box: list and questions")
struct BoxSeatTextTests {
    @Test("only y or yes shares the tree; no answer is no")
    func answers() {
        #expect(BoxSeatText.isYes("y") && BoxSeatText.isYes(" YES "))
        #expect(!BoxSeatText.isYes(nil) && !BoxSeatText.isYes("") && !BoxSeatText.isYes("n") && !BoxSeatText.isYes("yep"))
        #expect(BoxSeatText.sharedTreeQuestion(running: 1).contains("Parallel agents need git"))
        #expect(BoxSeatText.sharedTreeRefusal.text.contains("git init"))
    }

    @Test("each agent in a box is a row under it")
    func listRows() throws {
        let box = BoxListing(
            project: "/Users/chris/code/app", workspace: UUID(), state: .open,
            lastActive: Date(timeIntervalSince1970: 1_763_769_600), walls: ["vm"],
            agents: [
                .init(agent: "claude", ordinal: 0, branch: nil, detached: false),
                .init(agent: "codex", ordinal: 1, branch: "rv/codex-1", detached: true),
            ])
        let utc = try #require(TimeZone(identifier: "UTC"))
        #expect(BoxListRender.text([box], home: "/Users/chris", timeZone: utc) == """
            ◆ rv · 1 box
              ✓ ~/code/app   open · vm · Nov 22
                · claude · project tree
                · codex · worktree rv/codex-1 · detached

            """)
        let json = try RobotJSON.encode(BoxListRender.document([box]), options: .compactISO8601)
        #expect(json.contains(#""agents":[{"#))
        #expect(json.contains(#""branch":"rv\/codex-1""#) || json.contains(#""branch":"rv/codex-1""#))
    }
}
