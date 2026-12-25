import Foundation
import RVDomain
import RVEngine

/// What a repository's own files say about one file in it: whether git
/// passes over it (`.gitignore`), and whether git has it (the index). Read
/// here rather than asked of `git`, which an agent's settings can change.
struct GitRecords {
    private let root: String
    /// The files with rules for all of it, weakest first.
    private let general: [String]

    /// Nil: `folder` is in no repository.
    init?(of folder: String, home: String?) {
        guard let root = FilesystemLiveProbe.discoverRepositoryRoot(from: folder)?.rawValue else { return nil }
        self.root = root
        general = [
            home.map { $0 + "/.config/git/ignore" },
            GitLiveProbe.commonGitDir(repoRoot: root).map { $0 + "/info/exclude" },
        ].compactMap(\.self)
    }

    /// For a search that knows nothing of git but its `.gitignore` files, and
    /// only those in `folder` and below.
    init(from folder: String) {
        root = folder
        general = []
    }

    /// Whether a list of these files has `path` on it. What rv can't read
    /// counts as on it.
    func allows(_ path: String, _ view: ListedFiles.GitView) -> Bool {
        guard path.hasPrefix(root + "/") else { return true }
        let below = path.dropFirst(root.count + 1).split(separator: "/").map(String.init)
        return switch view {
        case .all: true
        case .notIgnored, .notIgnoredBelow: isIgnored(below) == false
        case .onlyIgnored: isIgnored(below)
        case .tracked: isTracked(below.joined(separator: "/"))
        }
    }

    /// The last rule that matches decides, the nearest folder's last of
    /// all; what is in an ignored folder is ignored with it.
    private func isIgnored(_ path: [String]) -> Bool {
        var rules = GitignoreRules()
        for text in general.compactMap(text) { rules.append(text, base: []) }
        for index in path.indices {
            let folder = Array(path[..<index])
            if let text = text(([root] + folder + [".gitignore"]).joined(separator: "/")) { rules.append(text, base: folder) }
            if rules.isIgnored(Array(path[...index]), isDirectory: index < path.count - 1) { return true }
        }
        return false
    }

    private func isTracked(_ path: String) -> Bool {
        guard let folder = GitLiveProbe.resolvedGitDir(repoRoot: root),
              let index = FileManager.default.contents(atPath: folder + "/index")
        else { return false }
        // Version 4 leaves out what two paths share, so none stands whole.
        if index.count > 8, index[index.startIndex + 7] == 4 { return true }
        let name = Data(path.utf8)
        // `.env` stands at the end of `src/.env` too: the name's length is
        // in the two bytes before it, or two further back when flags follow.
        func isWhole(_ start: Int) -> Bool {
            [2, 4].contains { back in
                start - back > index.startIndex
                    && Int(index[start - back] & 0x0F) << 8 | Int(index[start - back + 1]) == min(name.count, 0xFFF)
            }
        }
        var rest = index.startIndex..<index.endIndex
        while let found = index.range(of: name + [0], in: rest) {
            if isWhole(found.lowerBound) { return true }
            rest = (found.lowerBound + 1)..<index.endIndex
        }
        return false
    }

    private func text(_ path: String) -> String? {
        CustomPackDirectory.readBounded(path, followLinks: true).map { String(decoding: $0, as: UTF8.self) }
    }
}
