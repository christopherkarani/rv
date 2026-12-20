import ArgumentParser
import Foundation
import RVDomain
import RVPresentation
import RVService

extension Packs {
    /// `rv packs new <name>` (G5): a starter pack in `~/.config/rv/packs`
    /// that loads and passes `rv packs test` as written. It starts off.
    /// Writing rv's config is the owner's: the hook guard stops an agent
    /// from running this (`SelfProtectionGuard`).
    struct NewPack: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "new",
            abstract: "Start your own pack in ~/.config/rv/packs (it starts off)."
        )

        @Argument(help: "The pack's name: lowercase letters, digits and _ (acme_deploy).")
        var name: String

        func run() async throws {
            let home = try CommandContext.requireHome(command: "packs")
            let created: (id: PackID, path: String)
            do {
                created = try CustomPacksFacade.scaffold(name: name, home: home)
            } catch CustomPacksFacade.NewPackError.invalidName {
                try CommandContext.failError(
                    "A pack name is lowercase letters, digits and _, starting with a letter",
                    label: "For example:", commands: ["\(CommandVocabulary.Command.packs.invocation) new acme_deploy"])
            } catch CustomPacksFacade.NewPackError.exists(let path) {
                try CommandContext.failError(
                    "\(DisplayedText.field(path)) already exists; nothing changed",
                    label: "Test it:", commands: [CustomPackText.test(name)])
            } catch {
                try CommandContext.failError("\(DisplayedText.field(CustomPackText.folderShown)) could not be written; nothing changed.")
            }
            CommandContext.writeStdout(CustomPackText.created(path: created.path, id: created.id))
        }
    }
}

/// The words for the owner's own packs. One idea per line; next command last.
enum CustomPackText {
    static let folderShown = "~/.config/rv/packs"

    static func test(_ name: String) -> String {
        let id = name.hasPrefix(CustomPacksFacade.category + ".") ? name : "\(CustomPacksFacade.category).\(name)"
        return "\(CommandVocabulary.Command.packs.invocation) test \(DisplayedText.field(id))"
    }

    static func created(path: String, id: PackID) -> String {
        "  ✓ Wrote \(DisplayedText.field(path)). It starts off.\n"
            + "  → Write your rules, then: \(CommandVocabulary.Command.packs.invocation) test \(id.rawValue)\n"
    }

    /// `rv packs`'s line for a pack that did not load.
    static func refusedRow(_ problem: CustomPackProblem) -> RefusedPackRow {
        RefusedPackRow(label: problem.label, category: CustomPacksFacade.category, why: DisplayedText.field(problem.why))
    }

    static func label(_ problem: CustomPackProblem) -> String { problem.label }

    /// `rv packs test` for a pack that did not load.
    static func refusedTest(_ problem: CustomPackProblem) -> String {
        "  ✕ \(problem.label) did not load: \(DisplayedText.field(problem.why))\n"
            + "  → Fix it in \(folderShown)/\(problem.packID.flatMap(stem).map { $0 + ".json" } ?? DisplayedText.field(problem.fileName)), then test it again.\n"
    }

    /// `rv packs`'s warning for a pack `[packs]` turns on that did not load.
    static func enabledButRefused(_ problem: CustomPackProblem) -> String {
        let effect = problem.keywords.isEmpty
            ? "its rules are not checked until you fix it"
            : "rv stops commands with \(problem.keywords.map(DisplayedText.field).joined(separator: ", ")) until you fix it"
        return "warning: \(problem.label) is on but did not load: \(DisplayedText.field(problem.why)); \(effect)\n"
    }

    /// `rv protect` / `rv packs enable` for a pack that did not load.
    static func refusedChange(_ problem: CustomPackProblem) -> String {
        CLIErrorLine.text(
            "Pack \(problem.label) did not load, so nothing changed: \(DisplayedText.field(problem.why))",
            label: "See why:", commands: ["\(CommandVocabulary.Command.packs.invocation) test \(problem.label)"])
    }

    /// The copy that installs a tried file: the owner's to make.
    static func install(path: String, packID: PackID) -> String {
        let stem = stem(packID) ?? "NAME"
        return "cp \(shellWord(path)) \(folderShown)/\(stem).json"
    }

    private static func stem(_ id: PackID) -> String? {
        let prefix = CustomPacksFacade.category + "."
        return id.rawValue.hasPrefix(prefix) ? String(id.rawValue.dropFirst(prefix.count)) : nil
    }

    /// The path as one shell word: bare when it is plain, else single-quoted.
    private static func shellWord(_ text: String) -> String {
        let plain = text.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || "/._-~+".unicodeScalars.contains($0)
        }
        if plain, text.isEmpty == false { return text }
        return "'" + DisplayedText.field(text).replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
