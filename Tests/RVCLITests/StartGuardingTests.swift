import Foundation
import RVDomain
import RVHistory
import RVPolicy
import Testing
@testable import RVCLI

/// Bare `rv guard` (C6): closed, it is today's refusal; open, the card.
@Suite("rv guard, start guarding")
struct StartGuardingTests {
    static let offer = StartGuardingOffer(
        agents: [.claude, .codex, .cursor], days: 7, commandsChecked: 3_912, wouldStop: 11,
        wouldStopByPack: [.init(pack: "core.git", count: 6), .init(pack: "core.filesystem", count: 5),
                          .init(pack: "database.redis", count: 1)],
        unlocked: 8)

    static func writeConfig(_ home: HomeDirectory, _ json: String) throws {
        let directory = RVPolicyPaths.configDirectory(home: home)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: directory.appendingPathComponent("config.json"))
    }

    @Test("only bare rv guard is the card's; an agent name is the alias")
    func matches() {
        #expect(StartGuarding.matches(["guard"]))
        #expect(StartGuarding.matches(["guard", "claude"]) == false)
        #expect(StartGuarding.matches(["guard", "--help"]) == false)
        #expect(StartGuarding.matches(["watch"]) == false)
    }

    @Test("the judge in shadow (no setting) keeps the gate closed, even for the owner at a terminal")
    func shadowByDefault() throws {
        let home = try isolatedHome()
        let owner = HostModeRequester(atTerminal: true, callingHosts: [])
        #expect(StartGuarding.verdict(home: home, requester: owner) == .closed(.judgeInShadow))
        try Self.writeConfig(home, #"{"judge":{"mode":"shadow"}}"#)
        #expect(StartGuarding.verdict(home: home, requester: owner) == .closed(.judgeInShadow))
    }

    @Test("a live judge still needs the owner at a terminal")
    func liveNeedsOwner() throws {
        let home = try isolatedHome()
        try Self.writeConfig(home, #"{"judge":{"mode":"live"}}"#)
        let agent = HostModeRequester(atTerminal: false, callingHosts: [.claude])
        #expect(StartGuarding.verdict(home: home, requester: agent) == .closed(.notOwnerAtTerminal))
        #expect(StartGuarding.verdict(home: home, requester: .unattended) == .closed(.notOwnerAtTerminal))
    }

    @Test("closed, bare rv guard answers as it always did: name an agent, exit 64")
    func closedIsToday() {
        #expect(UnknownCommand.message(arguments: ["guard"])
            == "rv: rv guard needs an agent, as in rv guard claude. rv host lists them.\n")
    }

    @Test("the card reads as the frame")
    func card() {
        #expect(StartGuardingText.card(Self.offer) == """

              In 7 days of watching, rv checked 3,912 commands.

              would stop     ███████████  11   git 6 · files 5
              you unlocked   ████████      8


            """)
        #expect(StartGuardingText.question(Self.offer) == "  Guard Claude Code, Codex and Cursor?  [Y/n] ")
    }

    @Test("no unlocks: the line is left out")
    func noUnlocks() {
        var offer = Self.offer
        offer.unlocked = 0
        #expect(StartGuardingText.card(offer).contains("you unlocked") == false)
    }

    @Test("done names the undo, every time")
    func done() {
        #expect(StartGuardingText.done([.claude, .codex, .cursor])
            == "  ✓ Guarding 3 agents.   undo any time: rv watch <agent>\n")
        #expect(StartGuardingText.done([.claude]) == "  ✓ Guarding Claude Code.   undo any time: rv watch claude\n")
        #expect(StartGuardingText.always == "\n  Always stopped, in every mode: rm -rf ~ and /, rv's own files.\n")
    }

    @Test("nothing the card prints mentions the judge or shadow")
    func noShadowNudge() {
        let words = [StartGuardingText.card(Self.offer), StartGuardingText.question(Self.offer),
                     StartGuardingText.done(Self.offer.agents), StartGuardingText.always].joined().lowercased()
        #expect(words.contains("judge") == false)
        #expect(words.contains("shadow") == false)
        #expect(words.contains("laya") == false)
    }
}
