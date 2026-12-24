import RVDomain

/// `find`: what its expression takes, and what it runs on it.
extension FolderReads {
    mutating func find(_ args: [Flow]) -> Flow {
        let find = FindCommand(args)
        let base = find.folders.map { folder in
            let root = root(folder)
            return ListedFiles(
                root.path, depth: find.depth, links: find.links, style: .path(Self.lead(root.written)), test: find.test,
                leavesOut: find.prunes)
        }
        var output = Flow()
        for action in find.actions {
            let names = Flow(names: base.map { list in
                var list = list
                list.test = action.reached
                return list
            })
            switch action.does {
            case .prints: output = output + names
            case .printsRewritten: output = output + names.rewritten
            case .writes(let file): written[path(file)] = names
            case .nothing: continue
            case .runs(let words): output = output + started { $0.run(words, putting: names, for: "{}") }
            }
        }
        return find.actions.isEmpty ? Flow(names: base) : output
    }
}

/// A `find` command, read: `find src ( -name a -o -name b ) -type f -exec cat {} +`.
struct FindCommand {
    enum Act {
        case prints
        case printsRewritten
        case writes(String)
        case runs([FolderReads.Flow])
        /// `-delete`, `-quit`.
        case nothing
    }

    /// An action, and what a file must be for `find` to come to it.
    struct Action {
        var does: Act
        var reached: NameTest
    }

    /// The folders it looks in.
    private(set) var folders: [FolderReads.Flow]
    private(set) var links = ListedFiles.Links.listed
    private(set) var depth: Int?
    /// What a file must be to come to the end of the expression.
    private(set) var test = NameTest.yes
    private(set) var prunes: [NameTest] = []
    private(set) var actions: [Action] = []

    /// The expression, and how far it is read.
    private let words: [FolderReads.Flow]
    private var index = 0
    private var nesting = 0

    init(_ args: [FolderReads.Flow]) {
        var rest = args[...]
        while let option = rest.first?.text, ["-H", "-L", "-P", "-E", "-X", "-x", "-s", "-d"].contains(option) {
            if option == "-L" { links = .followed }
            rest = rest.dropFirst()
        }
        let named = rest.prefix { word in
            word.text.map { $0.hasPrefix("-") || ["(", ")", "!"].contains($0) } != true
        }
        folders = named.isEmpty ? [.word(".")] : Array(named)
        words = Array(rest.dropFirst(named.count))
        test = either(.yes)
        // A closer with no opener: read on, so no action is missed.
        while index < words.count {
            index += 1
            test = .any([test, either(.yes)])
        }
    }

    private var next: String? { index < words.count ? words[index].text ?? "" : nil }

    /// `a -o b`, `a , b`. `reached`: what holds for a file that gets here.
    private mutating func either(_ reached: NameTest) -> NameTest {
        var choices = [both(reached)]
        while let word = next, ["-o", "-or", ","].contains(word) {
            index += 1
            let earlier: [NameTest] = word == "," ? [] : choices.map { .not($0) }
            choices.append(both(.all([reached] + earlier)))
        }
        return choices.count == 1 ? choices[0] : .any(choices)
    }

    /// `a b`, `a -a b`.
    private mutating func both(_ reached: NameTest) -> NameTest {
        var parts: [NameTest] = []
        while let word = next, ["-o", "-or", ",", ")"].contains(word) == false {
            if ["-a", "-and"].contains(word) { index += 1; continue }
            parts.append(one(.all([reached] + parts)))
        }
        return parts.isEmpty ? .yes : .all(parts)
    }

    private mutating func one(_ reached: NameTest) -> NameTest {
        guard let word = next else { return .yes }
        index += 1
        switch word {
        case "!", "-not":
            return .not(one(reached))
        case "(":
            guard nesting < 32 else { return .unknown }
            nesting += 1
            defer { nesting -= 1 }
            let inside = either(reached)
            if next == ")" { index += 1 }
            return inside
        case "-name", "-iname", "-path", "-wholename", "-ipath", "-iwholename":
            guard let glob = value(), let text = glob.text, glob.isEmpty else { return .unknown }
            return NameTest(findOption: word, glob: text) ?? .unknown
        case "-type", "-xtype":
            let kinds = value()?.text ?? ""
            let tests = kinds.split(separator: ",").map { kind -> NameTest in
                kind == "d" ? .isFolder : kind == "l" ? .isLink : kind == "f" ? .all([.not(.isFolder), .not(.isLink)]) : .no
            }
            return tests.isEmpty ? .unknown : .any(tests)
        case "-maxdepth":
            depth = value()?.text.flatMap { Int($0) }.map { min(depth ?? $0, $0) } ?? depth
            return .yes
        case "-true", "-mindepth", "-depth", "-mount", "-xdev", "-daystart", "-warn", "-nowarn", "-noleaf", "-follow",
             "-ignore_readdir_race", "-regextype":
            if word == "-mindepth" || word == "-regextype" { _ = value() }
            return .yes
        case "-false", "-empty": return .no
        case "-prune":
            prunes.append(reached)
            return .yes
        case "-print", "-print0": return act(.prints, reached)
        case "-printf", "-ls":
            if word == "-printf" { _ = value() }
            return act(.printsRewritten, reached)
        case "-fprint", "-fprint0", "-fprintf", "-fls":
            let file = value()?.text ?? ""
            if word == "-fprintf" { _ = value() }
            return act(.writes(file), reached)
        case _ where SecretPathGuard.findRuns.contains(word):
            var command: [FolderReads.Flow] = []
            while let part = value(), part.text != ";" {
                if part.text == "+", command.last?.text == "{}" { break }
                command.append(part)
            }
            _ = act(.runs(command), reached)
            // What the command says of the file is not told.
            return .unknown
        case "-delete", "-quit":
            return act(.nothing, reached)
        case "-readable", "-writable", "-executable", "-nouser", "-nogroup":
            return .unknown
        default:
            // `-newer x`, `-size +1k`, `-mtime -2`: rv does not check it.
            if word.hasPrefix("-") { _ = value() }
            return .unknown
        }
    }

    private mutating func act(_ does: Act, _ reached: NameTest) -> NameTest {
        actions.append(Action(does: does, reached: reached))
        return .yes
    }

    private mutating func value() -> FolderReads.Flow? {
        guard index < words.count else { return nil }
        index += 1
        return words[index - 1]
    }
}

extension NameTest {
    /// `-name '*.py'`. Nil: `option` asks nothing of a name.
    init?(findOption option: String, glob: String) {
        switch option {
        case "-name", "-iname": self = .name(glob, foldsCase: option == "-iname")
        case "-path", "-wholename", "-ipath", "-iwholename": self = .path(glob, foldsCase: option.hasPrefix("-i"))
        default: return nil
        }
    }
}
