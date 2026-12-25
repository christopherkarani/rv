import Foundation
import Testing
@testable import RVCLI
import ArgumentParser

@Test func completions_listEveryParserCommand() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let known = RV.configuration.subcommands.compactMap { $0.configuration.commandName }
        + CommandAlias.leadingWords
    let retired = UnknownCommand.retiredCommands
    let names = known.filter { retired.contains($0) == false }
    let files = [
        root.appendingPathComponent("Resources/Completions/rv.bash"),
        root.appendingPathComponent("Resources/Completions/rv.zsh"),
        root.appendingPathComponent("Resources/Completions/rv.fish"),
    ]
    for file in files {
        let text = try String(contentsOf: file, encoding: .utf8)
        // Only what follows `rv` itself: `log` inside `login`, or `keep` under
        // `rv rule`, offers no top-level command.
        let offered = switch file.pathExtension {
        case "bash": text.firstMatch(of: /-W "([^"]*)"/).map { Set($0.1.split(separator: " ")) } ?? []
        case "zsh": Set((text.components(separatedBy: "_arguments").first ?? "").matches(of: /'([^:']+):/).map(\.output.1))
        default: Set(text.matches(of: /__fish_use_subcommand" -a "([^"]+)"/).map(\.output.1))
        }
        for name in names {
            #expect(offered.contains(Substring(name)), "\(file.lastPathComponent) missing \(name)")
        }
        // `rv unlock`, `rv allow-once` and `rv wait` only say rv uses no
        // codes, so no shell offers them. Whole words: "awaiting" is fine.
        let words = Set(text.split { $0.isLetter == false && $0 != "-" }.map(String.init))
        #expect(words.isDisjoint(with: retired), "\(file.lastPathComponent) offers a retired command")
    }
}

@Test func completions_offerPolicyCeilingSubcommands() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Resources/Completions", isDirectory: true)
    let names = PolicyCeilingCommand.configuration.subcommands.map { $0.configuration.commandName ?? "" }
    #expect(names == ["show", "set"])
    let bash = try String(contentsOf: root.appendingPathComponent("rv.bash"), encoding: .utf8)
    #expect(bash.contains("compgen -W \"show set\""))
    let zsh = try String(contentsOf: root.appendingPathComponent("rv.zsh"), encoding: .utf8)
    #expect(zsh.contains("'show:Print ceiling.toml' 'set:Replace ceiling.toml'"))
    let fish = try String(contentsOf: root.appendingPathComponent("rv.fish"), encoding: .utf8)
    for name in names {
        #expect(fish.contains("__fish_seen_subcommand_from ceiling\" -a \"\(name)\""))
    }
    // After `ceiling`, fish offers only its subcommands, not policy's.
    #expect(fish.contains("-n \"__fish_seen_subcommand_from policy\" -a") == false)
}
