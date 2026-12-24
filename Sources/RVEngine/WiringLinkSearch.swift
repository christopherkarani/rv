import RVDomain

/// What is at a path on disk.
package enum PlaceOnDisk: Sendable, Equatable {
    case nothing
    /// Where the link leads in the end.
    case link(to: String)
    case other
}

/// Finds the links a command may reach rv's wiring through
/// (`FilesystemAnalysisContext.wiringLinks`): `cl` in `cp x cl/`, where `cl`
/// leads to `~/.claude`, and the dotfiles folder `~/.claude` itself leads to.
package struct WiringLinkSearch {
    let home: String
    /// What is at an absolute path.
    let look: (String) -> PlaceOnDisk
    /// The names in a folder.
    let list: (String) -> [String]

    package init(home: String, look: @escaping (String) -> PlaceOnDisk, list: @escaping (String) -> [String]) {
        self.home = home
        self.look = look
        self.list = list
    }

    /// `context`'s working directory is a resolved path.
    package func links(namedBy command: ShellCommand, in context: FilesystemAnalysisContext) -> [WiringLink] {
        let kept = keptElsewhere()
        // Most commands name no link at all.
        lazy var map = WiringMap(home: home, links: kept)
        var found: [WiringLink] = []
        for path in Self.paths(namedBy: command, in: context) {
            for link in links(along: path, known: context.workingDirectory?.rawValue, isWiring: { map.isReached(from: $0) })
            where found.contains(link) == false && kept.contains(where: { $0.leadsTo == link.path }) == false {
                found.append(link)
            }
        }
        return kept + found
    }

    /// Where the wiring files are really kept, when one or a folder around
    /// it is a link. Not rv's programs: in a checkout of rv those may lead
    /// to a build folder.
    private func keptElsewhere() -> [WiringLink] {
        var kept: [WiringLink] = []
        var seen: Set<String> = []
        let programs = home + "/" + RVWiringPaths.binDirectory.joined(separator: "/") + "/"
        for file in RVWiringPaths.hookFiles(home: home) where file.hasPrefix(programs) == false {
            var path = home
            for part in [""] + file.dropFirst(home.count).split(separator: "/").map(String.init) {
                if part.isEmpty == false { path += "/" + part }
                guard seen.insert(path).inserted else { continue }
                let place = look(path)
                if place == .nothing { break }
                if case .link(let to) = place { kept.append(WiringLink(path: to, leadsTo: path, holdsFiles: true)) }
            }
        }
        return kept
    }

    /// The links to wiring on the way down `path`. `known` is a folder with
    /// no link on the way to it.
    private func links(along path: String, known: String?, isWiring: (String) -> Bool) -> [WiringLink] {
        var spelled = known.flatMap { path == $0 || path.hasPrefix($0 + "/") ? $0 : nil } ?? ""
        var parts = path.dropFirst(spelled.count).split(separator: "/")[...]
        while let part = parts.popFirst() {
            // The names a glob takes in, each under the glob's own spelling.
            let isGlob = part.contains { "*?[".contains($0) }
            let names = isGlob
                ? list(spelled.isEmpty ? "/" : spelled).filter { SecretPathGlob.matches(String(part), $0, .shell) } : [String(part)]
            let folder = spelled
            spelled += "/" + part
            var isThere = false
            var found: [WiringLink] = []
            for name in names {
                switch look(folder + "/" + name) {
                case .nothing: continue
                case .link(let to) where isWiring(to): found.append(WiringLink(path: spelled, leadsTo: to))
                case .link, .other: isThere = true
                }
            }
            if found.isEmpty == false { return found }
            if isThere == false || isGlob { return [] }
        }
        return []
    }

    /// The paths `command`'s words may be, in its own folder and in each
    /// one it enters.
    private static func paths(namedBy command: ShellCommand, in context: FilesystemAnalysisContext) -> Set<String> {
        let text = command.rawValue
        var folders = [context.workingDirectory]
        if ["cd", "pushd", "-C", "-D", "chdir"].contains(where: text.contains) {
            for segment in segmentsRun(by: command, in: context) where folders.contains(segment.context.workingDirectory) == false {
                folders.append(segment.context.workingDirectory)
            }
        }
        var paths: Set<String> = []
        for word in words(of: text) {
            for folder in folders {
                let path = lexicalFilesystemPath(word, workingDirectory: folder, homeDirectory: context.homeDirectory)
                if path.hasPrefix("/"), path != folder?.rawValue { paths.insert(path) }
            }
        }
        return paths
    }

    /// As written and as the shell reads them, also what is glued to an
    /// option (`-dcl`, `--directory=cl`).
    private static func words(of text: String) -> Set<String> {
        let read = ShellPipeline.tokenize(text).map(\.lexeme)
        let written = text.split { $0.isWhitespace || "'\"`();|&<>".contains($0) }.map(String.init)
        var words: Set<String> = []
        for word in read + written where word.contains(where: { "$`".contains($0) }) == false || isHomeAliasPath(word) {
            for word in word.contains("{") ? braceExpanded(word) ?? [word] : [word] {
                words.insert(word)
                if let equals = word.firstIndex(of: "=") { words.insert(String(word[word.index(after: equals)...])) }
                if word.hasPrefix("-"), word.count > 2 { words.insert(String(word.dropFirst(2))) }
            }
        }
        return words.filter { $0.isEmpty == false && $0 != "-" }
    }
}
