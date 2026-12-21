import Foundation
import RVIsolation
import Testing
@testable import RVCLI

/// `rv box list` and the start of a second agent in a shared box.
@Suite("Shared box: list and questions")
struct BoxSeatTextTests {
    @Test("each agent in a box is a row under it")
    func listRows() throws {
        let box = BoxListing(
            project: "/Users/chris/code/app", workspace: UUID(), state: .open,
            lastActive: Date(timeIntervalSince1970: 1_763_769_600), walls: ["vm"],
            agents: [
                .init(agent: "claude", ordinal: 0, branch: nil, detached: false),
                .init(agent: "codex", ordinal: 1, branch: "rv/codex-1", detached: true),
            ],
            running: [
                .init(agent: "claude", place: "ttys004", seconds: 41 * 60),
                .init(agent: "codex", place: "stepped away (Ctrl-] d)", seconds: nil),
            ], memoryInUseMiB: 1024)
        let utc = try #require(TimeZone(identifier: "UTC"))
        // Every box open: who runs in it, its memory, and how to end them.
        #expect(BoxListRender.text([box], home: "/Users/chris", timeZone: utc) == """
            ◆ rv box list · 1 box · 1 running · 1.0 GB in use

                ~/code/app   claude · ttys004 · 41 min   1.0 GB
                             codex · stepped away (Ctrl-] d)

            > Close boxes: rv box close · one: rv box close ~/code/app · all: rv box close --all

            """)
        let json = try RobotJSON.encode(BoxListRender.document([box]), options: .compactISO8601)
        #expect(json.contains(#""agents":[{"#))
        #expect(json.contains(#""branch":"rv\/codex-1""#) || json.contains(#""branch":"rv/codex-1""#))
    }
}
