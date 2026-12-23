import ArgumentParser
import RVDomain
import Testing
@testable import RVCLI

/// `CommandLeaf` is the one list of rv's commands. The parser, the help
/// pages and the command shapes are held to it here; the guard is held to
/// it in `CommandLeafGuardTests`.
@Suite("The command table matches the parser, help and command shapes")
struct CommandLeafTreeTests {
    /// Every command of the parser tree that runs something, by its words.
    private static let parsed: [String: any ParsableCommand.Type] = {
        func leaves(_ command: any ParsableCommand.Type, _ path: [String]) -> [(String, any ParsableCommand.Type)] {
            let subs = command.configuration.subcommands
            guard subs.isEmpty == false else { return [(path.joined(separator: " "), command)] }
            return subs.flatMap { leaves($0, path + [$0._commandName]) }
        }
        return Dictionary(uniqueKeysWithValues: leaves(RV.self, []))
    }()

    @Test func theTableIsTheParserTree() {
        let table = Set(CommandLeaf.allCases.map(\.rawValue))
        #expect(Set(Self.parsed.keys).subtracting(table) == [], "commands the table has not heard of")
        // Groups that also run on their own, and rv's own help.
        #expect(table.subtracting(Self.parsed.keys) == ["doctor", "help", "scan", "setup"])
    }

    @Test("every command has a help page", arguments: CommandLeaf.allCases)
    func everyCommandHasAHelpPage(leaf: CommandLeaf) {
        let topic = HelpDispatch.topic(arguments: leaf.words + ["--help"])
        #expect(topic != nil)
        // The front page is `rv help`'s own; for any other it means no page.
        #expect((topic == .root) == (leaf == .help))
    }

    /// A command that promises to only look is `.reads`, and one that
    /// changes a setting is neither `.reads` nor `.runs`.
    @Test func theShapesAgreeWithTheTable() throws {
        for (words, command) in Self.parsed {
            let power = try #require(CommandLeaf(rawValue: words)?.power)
            if command is any ReadCommand.Type { #expect(power == .reads, "\(words)") }
            if command is any GateCommand.Type { #expect(power != .reads && power != .runs, "\(words)") }
        }
    }
}
