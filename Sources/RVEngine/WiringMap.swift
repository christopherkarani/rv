import RVDomain

/// Where the files are that start rv's hook or rvd, for a path that may hold
/// globs (`~/.claude/*.json`) or a variable. The folders around them are the
/// person's own, so what a glob takes in is judged by those files alone
/// (`RVWiringPaths.hookFiles`); a path spelled out also by the rest of
/// rv's wiring (`RVWiringPaths.matches`).
struct WiringMap {
    private let home: String
    /// Rv's programs among them.
    private let hookFiles: [[String]]
    /// The rest: what an agent or systemd reads its orders from.
    private let orders: [[String]]
    /// The links on disk, and those the command makes.
    private(set) var links: [WiringLink]

    init(home: String, links: [WiringLink] = []) {
        self.home = home
        self.links = links
        var files = RVWiringPaths.hookFiles(home: home)
        for link in links where link.holdsFiles {
            files += files.filter { $0.isInside(link.leadsTo) }.map { link.path + $0.dropFirst(link.leadsTo.count) }
        }
        hookFiles = files.map(Self.parts)
        let programs = Self.parts(home + "/.local/bin")
        orders = hookFiles.filter { $0.starts(with: programs) == false }
    }

    /// `path` is one of rv's wiring files or, in any folder, a file an agent
    /// reads its hooks from (`RVWiringPaths.isHostSettingsFile`).
    func names(_ path: String) -> Bool { spellings(of: path).contains(where: isNamed) }

    private func isNamed(_ path: String) -> Bool {
        let parts = Self.parts(path)
        guard parts.contains(where: Self.isPattern) else {
            return RVWiringPaths.matches(path, home: home) || RVWiringPaths.isHostSettingsFile(path)
        }
        if hookFiles.contains(where: { Self.takesIn(parts, $0) }) { return true }
        // Only in a folder spelled out: `**/*.json` is the project's own.
        guard let name = parts.last else { return false }
        return Self.settingsFolders(parts.dropLast()).contains { Self.matches(name, $0, shell: true) }
    }

    /// `path` is a folder with such a file somewhere in it: `~/.claude`,
    /// home itself, `/`. `isLinkItself` when a link there would be meant,
    /// not where it leads.
    func isAbove(_ path: String, isLinkItself: Bool = false) -> Bool {
        spellings(of: path, isLinkItself: isLinkItself).contains { path in
            let parts = Self.parts(path)
            return hookFiles.contains { file in Self.reach(parts, in: file).contains { $0 < file.count } }
        }
    }

    /// `path` is one of these files or a folder around one, and goes away
    /// with whatever is there: a link goes, not what it leads to.
    func isLost(with path: String, isLinkItself: Bool) -> Bool {
        spellings(of: path, isLinkItself: isLinkItself).contains(where: isNamed) || isAbove(path, isLinkItself: isLinkItself)
    }

    /// `path` is the folder such a file is in, or one an agent reads its
    /// settings from: `~/.claude`, a project's `.claude`.
    func holds(_ path: String) -> Bool {
        holdsSettings(path) || spellings(of: path).contains { Self.isFolder($0, of: hookFiles) }
    }

    /// A file of any name, put in `path`, may be one an agent reads its
    /// orders from. Not in `~/.local/bin`, where people unpack programs of
    /// their own: there only rv's names count.
    func mayTakeAnyFile(_ path: String) -> Bool {
        holdsSettings(path) || spellings(of: path).contains { Self.isFolder($0, of: orders) }
    }

    /// The same for a folder of files, or an archive.
    func mayTakeAnything(_ path: String) -> Bool {
        holdsSettings(path) || spellings(of: path).contains { path in
            let parts = Self.parts(path)
            return orders.contains { file in Self.reach(parts, in: file).contains { $0 < file.count } }
        }
    }

    private static func isFolder(_ path: String, of files: [[String]]) -> Bool {
        let parts = parts(path)
        return files.contains { reach(parts, in: $0).contains($0.count - 1) }
    }

    /// `path` is a folder an agent reads its settings from, in any folder.
    func holdsSettings(_ path: String) -> Bool {
        spellings(of: path).contains { Self.settingsFolders(Self.parts($0)[...]).isEmpty == false }
    }

    /// The settings files an agent reads in the folder `parts` spells.
    private static func settingsFolders(_ parts: ArraySlice<String>) -> [String] {
        RVWiringPaths.hostSettingsShapes.compactMap { shape in
            let folder = shape.dropLast().map(foldedPathComponent)
            return Array(parts.suffix(folder.count)) == folder ? shape.last.map(foldedPathComponent) : nil
        }
    }

    // MARK: Links

    /// The command makes a link at `path` to `to`.
    mutating func link(_ path: String, to: String) { links.append(WiringLink(path: path, leadsTo: to)) }

    /// A link to `path` reaches one of these files, or takes a new one.
    func isReached(from path: String) -> Bool { names(path) || isAbove(path) || holdsSettings(path) }

    /// `path` is a link to one of these files or a folder around one.
    func isLink(_ path: String) -> Bool { links.contains { $0.holdsFiles == false && $0.path == path } }

    /// `folder` is in the place these files are really kept, or around it.
    func isNearFiles(_ folder: String) -> Bool {
        links.contains { $0.holdsFiles && ($0.path.isInside(folder) || folder.isInside($0.path)) }
    }

    /// `path`, and where it leads through each link. `isLinkItself`: a
    /// link at `path` is not followed, those on the way to it are.
    private func spellings(of path: String, isLinkItself: Bool = false) -> [String] {
        var all = [path]
        var next = 0
        // Real links shorten the way; the bound is for one that doesn't.
        while next < all.count, all.count < 64 {
            let spelled = all[next]
            for link in links where spelled.isInside(link.path) {
                if isLinkItself, link.holdsFiles == false, spelled == link.path { continue }
                let led = link.leadsTo + spelled.dropFirst(link.path.count)
                if all.contains(led) == false { all.append(led) }
            }
            next += 1
        }
        return all
    }

    // MARK: Paths with globs

    private static func parts(_ path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map { foldedPathComponent(unnamed(String($0))) }
    }

    /// A part with a variable, a substitution or `xargs`'s own `{}` in it,
    /// which may be any text.
    private static func unnamed(_ part: String) -> String {
        guard part.utf8.contains(where: { $0 == UInt8(ascii: "$") || $0 == UInt8(ascii: "`") || $0 == UInt8(ascii: "{") }) else {
            return part
        }
        let part = part.replacing("{}", with: "*")
        guard let start = part.firstIndex(where: { $0 == "$" || $0 == "`" }) else { return part }
        let after = part[part.index(after: start)...]
        let isName = after.first.map { $0.isLetter || $0 == "_" } ?? false
        let rest = isName ? after.drop { $0.isLetter || $0.isNumber || $0 == "_" } : ""
        return part[..<start] + "*" + rest
    }

    private static func isPattern(_ part: String) -> Bool { part.contains { "*?[".contains($0) } }

    /// `path` spells `file` or, where `file` is a folder, something in it.
    private static func takesIn(_ path: [String], _ file: [String]) -> Bool {
        // A `**` on the way says nothing yet of the name after it.
        path.indices.contains { index in
            (path[index] != "**" || index == path.count - 1)
                && reach(Array(path[...index]), in: file).contains(file.count)
        }
    }

    /// How many of `file`'s parts `path` may spell: several where `**`
    /// stands for any number of folders, none when it spells another file.
    private static func reach(_ path: [String], in file: [String]) -> Set<Int> {
        // `**` comes from zsh and from `find -name`: both see hidden files.
        let shell = path.contains("**") == false
        var ends: Set<Int> = [0]
        for part in path {
            if part == "**" {
                guard let first = ends.min() else { return [] }
                ends = Set(first...file.count)
            } else {
                ends = Set(ends.filter { $0 < file.count && matches(part, file[$0], shell: shell) }.map { $0 + 1 })
            }
        }
        return ends
    }

    private static func matches(_ pattern: String, _ name: String, shell: Bool) -> Bool {
        isPattern(pattern) ? SecretPathGlob.matches(pattern, name, shell ? .shell : .findName) : pattern == name
    }
}

private extension String {
    /// The path is `folder` or something in it.
    func isInside(_ folder: String) -> Bool {
        self == folder || hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }
}
