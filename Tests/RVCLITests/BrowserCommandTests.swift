import Foundation
import RVIsolation
import RVMCP
import RVTheme
import Testing
@testable import RVCLI

/// `rv browser` and `rv mcp <server> on box`, as the approved page has them
/// (https://claude.ai/artifact/XRY74xZsRqgeEgpKReUGsj).
@Suite("rv browser")
struct BrowserCommandTests {
    @Test("watch, share a site, forget a site", arguments: [
        ([], .watch),
        (["share", "https://staging.shop.com/login"], .share("staging.shop.com")),
        (["forget", "staging.shop.com"], .forget("staging.shop.com")),
    ] as [([String], BrowserCommand.Ask)])
    func asks(words: [String], ask: BrowserCommand.Ask) throws {
        #expect(try BrowserCommand.ask(words) == ask)
    }

    @Test("anything else says what to type", arguments: [
        (["share"], "Name the site to share."), (["forget"], "Name the site to forget."),
        (["open", "x.com"], "doesn't know"), (["share", "a.com", "b.com"], "doesn't know"),
        (["share", "localhost:3000"], "need no sharing"), (["share", "127.0.0.1"], "need no sharing"),
        (["share", "shop"], "isn't a website's name"),
    ])
    func refusals(words: [String], says: String) {
        let error = #expect(throws: CLIUsageError.self) { try BrowserCommand.ask(words) }
        #expect(error?.what.contains(says) == true, "\(String(describing: error))")
    }

    @Test("the terminal reads where things stand, and no picture", arguments: [
        (#"{"state": {"driver": "you", "agent": "claude"}}"#, .state(agent: "claude", driver: "you")),
        (#"{"shared": "staging.shop.com"}"#, .shared("staging.shop.com")),
        (#"{"unshared": true}"#, .unshared),
        (#"{"forgot": "staging.shop.com"}"#, .forgot("staging.shop.com")),
        (#"{"error": "no"}"#, .error("no")),
        (#"{"frame": "AAAA", "n": 1}"#, .other),
        ("half a li", .other),
    ] as [(String, BrowserMessage)])
    func messages(line: String, message: BrowserMessage) {
        #expect(BrowserMessage(Data(line.utf8)) == message)
    }

    @Test("turned on for one folder's box, and what that means")
    func onBox() {
        #expect(MCPServerRun.ask(["on", "box"]) == .box(off: false))
        #expect(MCPServerRun.ask(["off", "box"]) == .box(off: true))
        let ink = Ink(colorOffPalette)
        #expect(MCPServerRun.boxLines("open-computer-use", off: false, folder: "~/code/shop", ink: ink) == [
            "✓ open-computer-use is on for the box in ~/code/shop  from its next start",
            "  agents in that box can click and type on this Mac",
            "  > rv mcp open-computer-use off box   take it back",
        ])
        #expect(MCPServerRun.boxLines("open-computer-use", off: true, folder: "~/code/shop", ink: ink)
            == ["✓ open-computer-use is off for the box in ~/code/shop  from its next start"])
    }

    @Test("what stays out is said once under Ready, for the same servers")
    func heldNote() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-held-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(BoxMCPPickup.heldNote([], configDirectory: folder) == nil)
        let note = try #require(BoxMCPPickup.heldNote(["open-computer-use"], configDirectory: folder))
        #expect(note.name == "open-computer-use")
        #expect(note.why == "controls your Mac, off in boxes · turn it on")
        #expect(note.command == "rv mcp open-computer-use on box")
    }
}
