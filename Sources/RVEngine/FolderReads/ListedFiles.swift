import RVDomain

/// Files a command finds by looking in a folder instead of writing their
/// names: `find . -name '*.py'`, `ls -a`, `git ls-files -o`, `.*`.
///
/// Pure: whoever looks in the folder asks `takes` about each file there.
/// Where the choice depends on something rv does not check (a file's age,
/// its owner), the file counts as taken.
package struct ListedFiles: Sendable, Equatable {
    /// Which files git's records leave in.
    package enum GitView: Sendable, Equatable {
        case all
        /// `rg`, `fd`, `git ls-files -o --exclude-standard`.
        case notIgnored
        /// `ugrep --ignore-files`: only the `.gitignore` files in the folder
        /// it looks in and below it count, in a repository or not.
        case notIgnoredBelow
        /// `git ls-files -o -i`, `git clean -nX`.
        case onlyIgnored
        /// `git ls-files`, `git grep`, `git diff --name-only`.
        case tracked
    }

    /// What it does with a link to a file or a folder.
    package enum Links: Sendable, Equatable {
        /// `grep -r`, `rg`: passes over it.
        case leftOut
        /// `ls`, `find`: names it, and does not go into a folder it leads to.
        case listed
        /// `grep -R`, `find -L`: takes it for what it leads to.
        case followed
    }

    /// Absolute, with no `.` or `..` in it.
    package var folder: String
    /// How many folders deep it looks. Nil: all the way.
    package var depth: Int?
    /// Files that begin with a dot, and what is in folders that do.
    package var takesHidden: Bool
    package var git: GitView
    package var links: Links
    /// How a file's name is written on the list.
    var style: Style
    var test: NameTest
    /// Folders it does not go into: `-path ./x -prune`, `--exclude-dir=x`.
    var leavesOut: [NameTest]
    /// What the files must hold: `grep -l X`.
    package var holding: [Holding]

    init(
        _ folder: String, depth: Int? = nil, takesHidden: Bool = true, git: GitView = .all, links: Links = .listed,
        style: Style = .path(""), test: NameTest = .yes, leavesOut: [NameTest] = [], holding: [Holding] = []
    ) {
        self.folder = folder
        self.depth = depth
        self.takesHidden = takesHidden
        self.git = git
        self.links = links
        self.style = style
        self.test = test
        self.leavesOut = leavesOut
        self.holding = holding
    }

    /// `grep -l X`: files with a line it finds. `grep -L X`: files with none.
    package struct Holding: Sendable, Equatable {
        var steps: [LineStep]
        var finds: Bool
    }

    /// The line a list writes for a file.
    enum Style: Sendable, Equatable {
        /// `./src/a.py` for `find .`: the prefix, then the path.
        case path(String)
        /// `ls`: the name alone.
        case bare
        /// `ls -l`.
        case long
        /// `git status --short`, `git clean -n`: a word before the path.
        case marked(String)
        /// A filter rewrote it (`sed`, `cut`): any of the forms above.
        case rewritten

        func lines(for file: File) -> [String] {
            switch self {
            case .path(let prefix): [prefix + file.path]
            case .bare: [file.name]
            case .long: ["-rw-r--r--  1 me  staff  120 Jan  1 10:00 " + file.name]
            case .marked(let mark): [mark + " " + file.path]
            case .rewritten: [file.path, "./" + file.path, file.name]
            }
        }
    }

    /// A file or folder below `folder`.
    struct File: Sendable {
        /// Relative to the folder looked in: `src/a.py`.
        var path: String
        var isFolder = false
        var isLink = false

        var name: String { path.split(separator: "/").last.map(String.init) ?? path }
        var components: [Substring] { path.split(separator: "/") }
        /// The folders it is in, outermost first.
        var folders: [File] {
            let parts = components
            return parts.indices.dropLast().map { File(path: parts[...$0].joined(separator: "/"), isFolder: true) }
        }
    }

    /// Whether the file at `path` (relative to `folder`) is on the list. What
    /// git's records and the file's text say about it is the caller's to add.
    package func takes(_ path: String, isLink: Bool = false) -> Bool {
        let file = File(path: path, isLink: isLink && links != .followed)
        let parts = file.components
        if let depth, parts.count > depth { return false }
        if takesHidden == false, parts.contains(where: { $0.hasPrefix(".") }) { return false }
        if isLink, links == .leftOut { return false }
        if file.folders.contains(where: isLeftOut) { return false }
        var budget = PatternBudget()
        return test.answer(file, style, &budget) != .no
    }

    /// Whether it goes into the folder at `path`, found `level` folders down
    /// (1: right in `folder`).
    package func enters(_ path: String, level: Int) -> Bool {
        if let depth, level >= depth { return false }
        let folder = File(path: path, isFolder: true)
        return (takesHidden || folder.name.hasPrefix(".") == false) && isLeftOut(folder) == false
    }

    private func isLeftOut(_ folder: File) -> Bool {
        guard leavesOut.isEmpty == false else { return false }
        var budget = PatternBudget()
        return leavesOut.contains { $0.answer(folder, style, &budget) == .yes }
    }

    /// Whether some file named `name` could be on the list: no look in the
    /// folder is needed for `find . -name '*.py'`.
    package func mayTake(name: String) -> Bool {
        if takesHidden == false, name.hasPrefix(".") { return false }
        var budget = PatternBudget()
        return test.answer(byName: name, &budget) != .no
    }

    /// `cat s*`: what one folder holds under a name. A link there may lead to
    /// a secret file whatever it is called, and one folder is quick to read.
    package var isOneFolder: Bool {
        guard case .shell(let globs, whole: true, _) = test else { return false }
        return globs.count == 1 && globs != ["**"]
    }

    /// This list, narrowed by one more test (`| grep -v x`).
    func narrowed(by more: NameTest) -> ListedFiles {
        var narrowed = self
        narrowed.test = test == .yes ? more : .all([test, more])
        return narrowed
    }
}

/// What a list asks of a file's name.
indirect enum NameTest: Sendable, Equatable {
    case yes, no
    /// Something rv does not check: `-newer x`, `-size +1M`.
    case unknown
    /// `find -name`: the file's own name.
    case name(String, foldsCase: Bool)
    /// `find -path`: the whole name as it is written.
    case path(String, foldsCase: Bool)
    /// `git ls-files 'src/*'`: the path from the folder looked in.
    case below(String)
    case isFolder, isLink
    /// A shell pattern, folder by folder: `src/*/.e*`. `whole` false: what
    /// it names may be a folder the file is in (`grep -r X src/*`).
    case shell([String], whole: Bool, takesHidden: Bool)
    /// `grep`: the line that names the file.
    case line(LinePattern)
    /// `fd`: a pattern on the file's own name.
    case named(LinePattern)
    case not(NameTest)
    case all([NameTest])
    case any([NameTest])

    enum Answer { case yes, no, unknown }

    func answer(_ file: ListedFiles.File, _ style: ListedFiles.Style, _ budget: inout PatternBudget) -> Answer {
        switch self {
        case .yes: return .yes
        case .no: return .no
        case .unknown: return .unknown
        case .name(let glob, let foldsCase):
            return .init(SecretPathGlob.matches(glob, file.name, foldsCase ? .findNameFolded : .findName))
        case .path(let glob, let foldsCase):
            return .agreed(style.lines(for: file).map {
                SecretPathGlob.matches(glob, $0, foldsCase ? .findNameFolded : .findName)
            })
        case .below(let glob): return .init(SecretPathGlob.matches(glob, file.path, .findName))
        case .isFolder: return .init(file.isFolder)
        case .isLink: return .init(file.isLink)
        case .shell(let globs, let whole, let takesHidden):
            return .init(Self.shell(globs[...], file.components[...], whole: whole, takesHidden: takesHidden))
        case .line(let pattern):
            return .agreed(style.lines(for: file).map { pattern.isFound(in: $0, &budget) })
        case .named(let pattern): return .agreed([pattern.isFound(in: file.name, &budget)])
        case .not(let test): return test.answer(file, style, &budget).opposite
        case .all(let tests): return .all(tests.map { $0.answer(file, style, &budget) })
        case .any(let tests): return .any(tests.map { $0.answer(file, style, &budget) })
        }
    }

    /// The answer for any file called `name`, wherever it is.
    func answer(byName name: String, _ budget: inout PatternBudget) -> Answer {
        switch self {
        case .yes: return .yes
        case .no, .isFolder: return .no
        case .unknown, .isLink, .path, .below, .line: return .unknown
        case .name, .named: return answer(ListedFiles.File(path: name), .bare, &budget)
        case .shell(let globs, let whole, let takesHidden):
            guard whole, let last = globs.last else { return .unknown }
            return Self.shell([last], [name[...]], whole: true, takesHidden: takesHidden) ? .unknown : .no
        case .not(let test): return test.answer(byName: name, &budget).opposite
        case .all(let tests): return .all(tests.map { $0.answer(byName: name, &budget) })
        case .any(let tests): return .any(tests.map { $0.answer(byName: name, &budget) })
        }
    }

    /// The shell's own matching, one folder at a time: a leading dot must be
    /// spelled, and `**` is any number of folders.
    private static func shell(
        _ globs: ArraySlice<String>, _ parts: ArraySlice<Substring>, whole: Bool, takesHidden: Bool
    ) -> Bool {
        guard let glob = globs.first else { return whole ? parts.isEmpty : true }
        if glob == "**" {
            if shell(globs.dropFirst(), parts, whole: whole, takesHidden: takesHidden) { return true }
            guard let part = parts.first, takesHidden || part.hasPrefix(".") == false else { return false }
            return globs.count == 1 && parts.count == 1
                || shell(globs, parts.dropFirst(), whole: whole, takesHidden: takesHidden)
        }
        guard let part = parts.first, SecretPathGlob.matches(glob, String(part), takesHidden ? .findName : .shell) else {
            return false
        }
        return shell(globs.dropFirst(), parts.dropFirst(), whole: whole, takesHidden: takesHidden)
    }
}

extension NameTest.Answer {
    init(_ isTrue: Bool) { self = isTrue ? .yes : .no }

    var opposite: Self {
        switch self {
        case .yes: .no
        case .no: .yes
        case .unknown: .unknown
        }
    }

    /// One answer when every form of a name gives the same one.
    static func agreed(_ answers: [Bool?]) -> Self {
        guard let first = answers.first ?? nil, answers.allSatisfy({ $0 == first }) else { return .unknown }
        return .init(first)
    }

    static func all(_ answers: [Self]) -> Self {
        answers.contains(.no) ? .no : answers.contains(.unknown) ? .unknown : .yes
    }

    static func any(_ answers: [Self]) -> Self {
        answers.contains(.yes) ? .yes : answers.contains(.unknown) ? .unknown : .no
    }
}
