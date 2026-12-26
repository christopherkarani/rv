/// The folders a command may run in: one for every way the shell can get
/// there. More than `limit` are one no rv can name.
struct FolderStates: Equatable {
    private(set) var all: [DirectoryTracker]
    static let limit = 16

    init(_ all: [DirectoryTracker] = []) { self.all = all }

    var isEmpty: Bool { all.isEmpty }

    /// A folder rv cannot name, for the shell `tracker` follows.
    static func unknown(like tracker: DirectoryTracker) -> FolderStates {
        FolderStates([DirectoryTracker(working: nil, home: tracker.home)])
    }

    mutating func formUnion(_ other: FolderStates) {
        for state in other.all where all.contains(state) == false {
            guard all.count < Self.limit else {
                self = .unknown(like: state)
                return
            }
            all.append(state)
        }
    }

    func union(_ other: FolderStates) -> FolderStates {
        var joined = self
        joined.formUnion(other)
        return joined
    }

    func map(_ transform: (DirectoryTracker) -> DirectoryTracker) -> FolderStates {
        all.reduce(into: FolderStates()) { $0.formUnion(FolderStates([transform($1)])) }
    }
}

/// One command of a text whose folder is followed.
enum FolderCommand {
    /// A program, by its place in the list of commands, and its words.
    case program(Int, words: [String])
    /// The commands a wrapper runs (`sudo`, `bash -c`), in a shell of their
    /// own unless it is `command`, and the folder it names (`env -C`).
    case wrapped(SegmentTree<FolderCommand>.List, inOwnShell: Bool, folder: String?)
    /// The commands assignment values run, then the command they are for.
    case assigned(values: [SegmentTree<FolderCommand>.List], SegmentTree<FolderCommand>.List)
    /// What an assignment's value printed: no command of its own.
    case nothing
}

/// Follows the shell through a text and notes the folders each command may
/// run in.
///
/// A `cd` is taken to work unless the text says what happens when it does
/// not: after `cd ~ || cd repo` the shell is in one of the two, and after
/// `cd x; ` it is in `x`. Any other command may fail, `echo` and its like
/// aside: after `make && cd x; ` the shell is in either folder. What a subshell, a pipeline or a background list does to the
/// folder ends with it. A loop is followed until its folders repeat, and a
/// function where it is called.
struct FolderFlow {
    typealias Tree = SegmentTree<FolderCommand>

    /// Where the shell may be after something ran.
    private struct Outcome {
        var worked: FolderStates
        var failed = FolderStates()
        /// Of `failed`, those of a command that may well fail.
        var doubted = FolderStates()

        static let never = Outcome(worked: FolderStates())
        static func anyway(_ states: FolderStates) -> Outcome { Outcome(worked: states, failed: states) }

        /// Where the next command of a list runs. When all that worked left
        /// the list (`cd x && exit`), what comes next runs after a failure.
        var next: FolderStates {
            let states = worked.union(doubted)
            return states.isEmpty ? failed : states
        }

        /// Where what follows `||` runs: `cd web && make || true` speaks of
        /// `make`, `cd web || true` of the `cd`.
        var otherwise: FolderStates { doubted.isEmpty ? failed : doubted }
    }

    /// The folders each program was reached in, by its place.
    private(set) var visits: [Int: FolderStates] = [:]
    /// Commands left to follow; past it no folder is known.
    private var budget: Int
    /// Each body a function may have: more than one when a branch sets it.
    private var functions: [String: [Tree.Member]] = [:]
    /// How many branches the text now followed is in.
    private var branches = 0
    private var calls = 0
    private var loops = 0
    private var groups = 0
    /// Where `return`, and where `break` and `continue`, leave from.
    private var returned = FolderStates()
    private var broken = FolderStates()
    /// The last folders anything ran in, for commands nothing reaches.
    private var reached: FolderStates
    /// The folder a wrapper names, from the folder it is named in.
    private let entering: (String, DirectoryTracker) -> String?

    private static let maxCalls = 8
    private static let maxDefinitions = 4
    /// Commands that do not fail in a line anyone means.
    private static let sure: Set<String> = [
        "echo", "printf", "print", "true", ":", "pwd", "export", "declare", "typeset", "local", "readonly", "set",
        "unset", "shopt", "setopt", "alias", "umask", "trap", "hash", "sleep", "clear", "mkdir", "touch",
    ]
    private static let maxRounds = 4

    private init(from start: FolderStates, budget: Int, entering: @escaping (String, DirectoryTracker) -> String?) {
        self.budget = budget
        self.entering = entering
        reached = start
    }

    /// The folders of each of `count` programs in `trees`, each text read
    /// from `start`. `moves` is false when none of them leaves its folder.
    static func folders(
        of trees: [Tree], count: Int, moves: Bool, from start: DirectoryTracker,
        entering: @escaping (String, DirectoryTracker) -> String?
    ) -> [[DirectoryTracker]] {
        let start = FolderStates([start])
        guard moves else { return Array(repeating: start.all, count: count) }
        let unknown = FolderStates.unknown(like: start.all[0])
        var visits: [Int: FolderStates] = [:]
        for tree in trees {
            var flow = FolderFlow(from: start, budget: 1024 + count * 4, entering: entering)
            _ = flow.run(tree.list, from: start)
            let isLost = flow.budget < 0 || tree.isWhole == false
            for (place, states) in flow.visits { visits[place] = isLost ? states.union(unknown) : states }
        }
        return (0..<count).map { (visits[$0] ?? unknown).all }
    }

    // MARK: Lists

    private mutating func run(_ list: Tree.List, from start: FolderStates) -> Outcome {
        // What nothing reaches (after `exit`) is still read, where the
        // shell last was.
        var here = start.isEmpty ? reached : start
        var isDead = start.isEmpty
        var last = Outcome(worked: here)
        for chain in list.chains {
            let outcome = run(chain, from: here)
            if chain.inBackground {
                last = Outcome(worked: here)
                continue
            }
            if isDead == false { last = outcome }
            if outcome.next.isEmpty { isDead = true } else { here = outcome.next }
        }
        return isDead ? .never : last
    }

    private mutating func run(_ chain: Tree.Chain, from start: FolderStates) -> Outcome {
        var outcome = run(chain.first, from: start)
        for (connector, pipeline) in chain.rest {
            let next = inBranch { $0.run(pipeline, from: connector == .or ? outcome.otherwise : outcome.worked) }
            if connector == .or {
                outcome = Outcome(worked: outcome.worked.union(next.worked), failed: next.failed, doubted: next.doubted)
            } else {
                outcome = Outcome(
                    worked: next.worked, failed: outcome.failed.union(next.failed),
                    doubted: outcome.doubted.union(next.doubted))
            }
        }
        return outcome
    }

    /// bash runs every part of a pipeline in a shell of its own, zsh the
    /// last one in this shell.
    private mutating func run(_ pipeline: [Tree.Member], from start: FolderStates) -> Outcome {
        guard let last = pipeline.last else { return .anyway(start) }
        guard pipeline.count > 1 else { return run(last, from: start) }
        for member in pipeline.dropLast() { apart { _ = $0.run(member, from: start) } }
        let outcome = run(last, from: start)
        return Outcome(
            worked: start.union(outcome.worked), failed: start.union(outcome.failed), doubted: outcome.doubted)
    }

    private mutating func run(_ member: Tree.Member, from start: FolderStates) -> Outcome {
        for aside in member.asides { apart { _ = $0.run(aside, from: start) } }
        guard let body = member.body else { return .anyway(start) }
        let outcome = run(body, from: start)
        guard member.isNegated else { return outcome }
        return Outcome(worked: outcome.failed, failed: outcome.worked, doubted: outcome.worked)
    }

    /// Runs `body` in a shell of its own: `break` and `return` end there.
    private mutating func apart(_ body: (inout Self) -> Void) {
        let before = (returned, broken, functions, calls, loops)
        body(&self)
        (returned, broken, functions, calls, loops) = before
    }

    private mutating func inBranch<Result>(_ body: (inout Self) -> Result) -> Result {
        branches += 1
        defer { branches -= 1 }
        return body(&self)
    }

    // MARK: Compound commands

    private mutating func run(_ body: Tree.Body, from start: FolderStates) -> Outcome {
        switch body {
        case .command(let command):
            return run(command, from: start)
        case .group(let list):
            return loops > 0 ? run(list, from: start) : group(list, from: start)
        case .subshell(let list):
            return runApart(list, from: start)
        case .function(let name, let member):
            apart { _ = $0.run(member, from: start) }
            // A branch adds a body to the one the function had.
            functions[name] = (branches > 0 ? functions[name] ?? [] : []) + [member]
            return Outcome(worked: start)
        case .conditional(let conditions, let otherwise):
            var after = FolderStates()
            var untaken = start
            for branch in conditions {
                let condition = run(branch.condition, from: untaken)
                after.formUnion(inBranch { $0.run(branch.body, from: condition.worked).next })
                untaken = condition.failed
            }
            return .anyway(after.union(otherwise.map { list in inBranch { $0.run(list, from: untaken).next } } ?? untaken))
        case .loop(let condition, let body, let until):
            return inBranch { $0.loop(while: condition, body, until: until, from: start) }
        case .cases(let arms):
            var after = start
            var falling = FolderStates()
            for arm in arms {
                let end = inBranch { $0.run(arm, from: start.union(falling)).next }
                after.formUnion(end)
                falling = arm.fallsThrough ? end : FolderStates()
            }
            return .anyway(after)
        }
    }

    /// A loop over words the text gives is written out as a group of its
    /// passes (`LiteralForLoops`): a `continue` there left its own pass, and
    /// is read as leaving the group.
    private mutating func group(_ list: Tree.List, from start: FolderStates) -> Outcome {
        let outer = broken
        broken = FolderStates()
        groups += 1
        var outcome = run(list, from: start)
        groups -= 1
        outcome.worked.formUnion(broken)
        broken = outer
        return outcome
    }

    private mutating func loop(
        while condition: Tree.List, _ body: Tree.List, until: Bool, from start: FolderStates
    ) -> Outcome {
        guard start.isEmpty == false else {
            _ = run(condition, from: start)
            _ = run(body, from: start)
            return .never
        }
        let outer = broken
        broken = FolderStates()
        loops += 1
        defer {
            broken = outer
            loops -= 1
        }
        var entry = start
        var left = FolderStates()
        for round in 0...Self.maxRounds {
            let test = run(condition, from: entry)
            left.formUnion(until ? test.worked : test.failed)
            let again = entry.union(run(body, from: until ? test.failed : test.worked).next).union(broken)
            if again == entry { break }
            // Each round ends in another folder (`cd ..`).
            entry = round + 1 < Self.maxRounds ? again : again.map { DirectoryTracker(working: nil, home: $0.home) }
        }
        return .anyway(left.union(broken))
    }

    private mutating func runApart(_ list: Tree.List, from start: FolderStates) -> Outcome {
        var doubted = FolderStates()
        apart {
            let end = $0.run(list, from: start)
            // `(exit 1) && cd x`.
            if end.doubted.isEmpty == false || end.worked.isEmpty { doubted = start }
        }
        return Outcome(worked: start, failed: start, doubted: doubted)
    }

    // MARK: Commands

    private mutating func run(_ command: FolderCommand, from start: FolderStates) -> Outcome {
        switch command {
        case .nothing:
            // `X=$(make)` fails when `make` does.
            return Outcome(worked: start, failed: start, doubted: start)
        case .assigned(let values, let list):
            for value in values { apart { _ = $0.run(value, from: start) } }
            guard list.chains.isEmpty else { return run(list, from: start) }
            return Outcome(worked: start, failed: start, doubted: values.isEmpty ? FolderStates() : start)
        case .wrapped(let list, let inOwnShell, let folder):
            guard inOwnShell else { return run(list, from: start) }
            guard let folder else { return runApart(list, from: start) }
            let inside = start.map { DirectoryTracker(working: entering(folder, $0), home: $0.home) }
            apart { _ = $0.run(list, from: inside) }
            return .anyway(start)
        case .program(let place, let words):
            return run(place, words, from: start)
        }
    }

    private mutating func run(_ place: Int, _ words: [String], from start: FolderStates) -> Outcome {
        budget -= 1
        visits[place, default: FolderStates()].formUnion(start.isEmpty ? reached : start)
        guard start.isEmpty == false else { return .never }
        reached = start
        let words = afterRedirects(words)
        guard budget >= 0, let head = words.first else { return .anyway(start) }
        if let bodies = functions[head] { return call(bodies, from: start) }
        switch head {
        case "exit" where words.count <= 2:
            return .never
        case "return" where words.count <= 2 && calls > 0:
            returned.formUnion(start)
            return .never
        case "break" where words.count <= 2 && loops + groups > 0,
            "continue" where words.count <= 2 && loops + groups > 0:
            broken.formUnion(start)
            return .never
        case "trap" where words.contains(where: ["ERR", "DEBUG", "RETURN"].contains):
            // Runs in this shell after any later command.
            return .anyway(start.union(handler(words, from: start)))
        case "mapfile", "readarray":
            return .anyway(start.union(handler(words, from: start)))
        default:
            guard DirectoryTracker.moves(words) else {
                return Outcome(worked: start, failed: start, doubted: Self.sure.contains(head) ? FolderStates() : start)
            }
            let moved = start.map { state in
                var state = state
                state.apply(tokens: words)
                return state
            }
            return Outcome(worked: moved, failed: start)
        }
    }

    /// Where a function named among a command's `words` leaves the shell,
    /// or code there that moves it.
    private mutating func handler(_ words: [String], from start: FolderStates) -> FolderStates {
        var after = FolderStates()
        for word in words.dropFirst() {
            if let bodies = functions[word] {
                after.formUnion(call(bodies, from: start).next)
            } else if splitSegments(word).contains(where: { DirectoryTracker.moves(tokenizeFilesystemWords($0)) }) {
                after.formUnion(start.map { DirectoryTracker(working: nil, home: $0.home) })
            }
        }
        return after
    }

    private mutating func call(_ bodies: [Tree.Member], from start: FolderStates) -> Outcome {
        guard calls < Self.maxCalls, bodies.count <= Self.maxDefinitions else {
            return .anyway(start.map { DirectoryTracker(working: nil, home: $0.home) })
        }
        let outer = (returned, broken, loops)
        (returned, broken, loops) = (FolderStates(), FolderStates(), 0)
        calls += 1
        var outcome = Outcome.never
        for body in bodies {
            let end = run(body, from: start)
            outcome = Outcome(
                worked: outcome.worked.union(end.worked), failed: outcome.failed.union(end.failed),
                doubted: outcome.doubted.union(end.doubted))
        }
        calls -= 1
        outcome.worked.formUnion(returned)
        outcome.failed.formUnion(returned)
        (returned, broken, loops) = outer
        return outcome
    }
}

/// `words` without the redirects written before the command's name.
func afterRedirects(_ words: [String]) -> [String] {
    var rest = words[...]
    while let first = rest.first, let sign = first.firstIndex(where: { $0.isNumber == false }),
          "<>".contains(first[sign]) || first[sign...].hasPrefix("&>")
    {
        rest.removeFirst()
        // The file is a word of its own, after a bare operator.
        if first.allSatisfy({ $0.isNumber || "<>&|".contains($0) }), first.last?.isNumber == false { rest = rest.dropFirst() }
    }
    return Array(rest)
}
