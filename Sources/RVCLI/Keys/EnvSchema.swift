import Foundation
import RVIsolation
import RVSecrets
import RVTheme

/// Writes a project's `.env.schema` from the names in its `.env` files, so
/// rv, Varlock and a teammate all know which keys it needs. Names only.
enum EnvSchema {
    /// The file, as Varlock reads it: a header, then one name a paragraph.
    static func text(_ names: [String]) -> String {
        var lines = [
            "# The keys this project needs. Names only: values never go in this file.",
            "# rv and Varlock both read it, so commit it.",
            "#",
            "# @defaultSensitive=true @defaultRequired=true",
            "# ---",
            "",
        ]
        for name in names {
            let service = KeyBook.service(named: name)
            if let page = service.page { lines.append("# \(service.title): https://\(page)") }
            lines += ["\(name)=", ""]
        }
        return lines.joined(separator: "\n")
    }

    /// The key names in the project's own files, in the order they appear.
    static func names(in root: URL) -> [String] {
        MCPFixText.unique(ProjectEnvFiles.keys(in: root).map(\.name))
    }

    /// Asks once for a project with keys in `.env` and no list. Nil when
    /// there is nothing to list, it was turned down before, or now.
    static func offer(
        from directory: URL, home: URL, configDirectory: URL, ink: Ink, say: (String) -> Void, ask: (InkChoice) -> Int
    ) -> ProjectKeys? {
        guard let root = ProjectKeys.unlistedRoot(from: directory, home: home),
            KeyProjects.load(configDirectory)?.projects[root.path]?.noList != true
        else { return nil }
        let names = names(in: root)
        guard names.isEmpty == false else { return nil }
        let project = KeysBoard.field(root.lastPathComponent)
        say("  \(project)'s .env has \(names.count) key\(names.count == 1 ? "" : "s") and no list of them.")
        guard ask(InkChoice(ink: ink, question: "Write the names to \(ProjectKeys.fileName)?", answers: ["Yes", "no"])) == 0 else {
            KeyProjects.update(configDirectory) { projects in
                projects.projects[root.path, default: KeyProjects.Project(seen: Date())].noList = true
            }
            return nil
        }
        guard let written = write(names, in: root) else {
            say("  \(ink.stopped) rv couldn't write \(ProjectKeys.fileName) here")
            return nil
        }
        say("  \(ink.done) \(ProjectKeys.fileName)  \(ink.detail("names only, safe to commit"))")
        return written
    }

    /// Never writes over a file that is there.
    static func write(_ names: [String], in root: URL) -> ProjectKeys? {
        let file = root.appendingPathComponent(ProjectKeys.fileName, isDirectory: false)
        guard (try? Data(text(names).utf8).write(to: file, options: [.withoutOverwriting])) != nil,
            case .found(let project) = ProjectKeys.read(file)
        else { return nil }
        return project
    }
}
