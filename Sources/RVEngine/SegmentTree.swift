/// A shell text as the commands in it run: lists of chains, pipelines, and
/// the compound commands between them. `Command` is whatever its builder
/// makes of one segment.
struct SegmentTree<Command> {
    struct List {
        var chains: [Chain] = []
        /// Ends in `;&`: the next arm of the `case` runs after it.
        var fallsThrough = false
    }

    /// `a && b || c`.
    struct Chain {
        var first: [Member]
        var rest: [(connector: SegmentConnector, pipeline: [Member])] = []
        var inBackground = false
    }

    /// One command of a pipeline.
    struct Member {
        var body: Body?
        /// Its substitutions and redirects.
        var asides: [List] = []
        var isNegated = false
    }

    indirect enum Body {
        case command(Command)
        case group(List)
        case subshell(List)
        case function(String, Member)
        case conditional([(condition: List, body: List)], otherwise: List?)
        case loop(condition: List, body: List, until: Bool)
        case cases([List])
    }

    var list = List()
    /// Every opener met its closer. False: which commands run after which
    /// is not known.
    var isWhole = true
}

/// The steps of a text, its commands in the order `splitSegments` lists them.
struct SegmentSteps: SegmentSink {
    enum Step {
        case command(String)
        case word(ShellStructureWord)
        case opens(SegmentScope)
        case closes
        case gap(SegmentConnector)
    }

    private(set) var steps: [Step] = []

    init(_ text: String) { splitSegments(text, into: &self) }

    mutating func command(_ text: String) { steps.append(.command(text)) }
    mutating func word(_ word: ShellStructureWord) { steps.append(.word(word)) }
    mutating func opens(_ scope: SegmentScope) { steps.append(.opens(scope)) }
    mutating func closes() { steps.append(.closes) }
    mutating func gap(_ text: String) { steps.append(.gap(SegmentConnector(gap: text))) }
}

extension SegmentTree {
    /// Reads `text`; `command` is asked about each segment once, in order.
    init(_ text: String, command: (String) -> Command) {
        let commands = SegmentSteps(text).steps.map { step -> SegmentTreeParser<Command>.Step in
            switch step {
            case .command(let text): .command(command(text))
            case .word(let word): .word(word)
            case .opens(let scope): .opens(scope)
            case .closes: .closes
            case .gap(let connector): .gap(connector)
            }
        }
        var parser = SegmentTreeParser(steps: commands)
        list = parser.list()
        isWhole = parser.isWhole && parser.isAtEnd
    }
}

private struct SegmentTreeParser<Command> {
    typealias Tree = SegmentTree<Command>

    enum Step {
        case command(Command)
        case word(ShellStructureWord)
        case opens(SegmentScope)
        case closes
        case gap(SegmentConnector)
    }

    /// Nesting past it is not followed: the tree is not whole.
    private static var maxDepth: Int { 48 }

    let steps: [Step]
    private var index = 0
    private var depth = 0
    private(set) var isWhole = true

    init(steps: [Step]) { self.steps = steps }

    var isAtEnd: Bool { index >= steps.count }

    /// The word a list ends before, or nil when it goes on.
    private var closer: ShellStructureWord? {
        guard index < steps.count, case .word(let word) = steps[index] else { return nil }
        switch word {
        case .then, .elif, .else, .fi, .do, .done, .arm, .esac: return word
        case .if, .while, .until, .for, .case, .not, .coproc, .function: return nil
        }
    }

    private var isAtListEnd: Bool {
        guard index < steps.count else { return true }
        if case .closes = steps[index] { return true }
        return closer != nil
    }

    private mutating func takes(_ word: ShellStructureWord) -> Bool {
        guard closer == word else { return false }
        index += 1
        return true
    }

    private mutating func expects(_ word: ShellStructureWord) {
        if takes(word) == false { isWhole = false }
    }

    mutating func list() -> Tree.List {
        var list = Tree.List()
        depth += 1
        defer { depth -= 1 }
        guard depth <= Self.maxDepth else {
            isWhole = false
            index = steps.count
            return list
        }
        while isAtListEnd == false {
            if case .gap(let connector) = steps[index] {
                list.fallsThrough = connector == .fallThrough
                index += 1
                continue
            }
            list.chains.append(chain(&list.fallsThrough))
        }
        return list
    }

    private mutating func chain(_ fallsThrough: inout Bool) -> Tree.Chain {
        var chain = Tree.Chain(first: [])
        var pipeline: [Tree.Member] = []
        var connector: SegmentConnector?
        func close(_ chain: inout Tree.Chain, _ pipeline: [Tree.Member], _ connector: SegmentConnector?) {
            if let connector { chain.rest.append((connector, pipeline)) } else { chain.first = pipeline }
        }
        while isAtListEnd == false {
            pipeline.append(member())
            guard index < steps.count, case .gap(let next) = steps[index] else { break }
            index += 1
            fallsThrough = next == .fallThrough
            switch next {
            case .pipe:
                continue
            case .and, .or:
                close(&chain, pipeline, connector)
                (pipeline, connector) = ([], next)
                continue
            case .background:
                chain.inBackground = true
            case .next, .fallThrough:
                break
            }
            break
        }
        close(&chain, pipeline, connector)
        return chain
    }

    /// All there is up to the next gap.
    private mutating func member() -> Tree.Member {
        var member = Tree.Member()
        while index < steps.count {
            let step = steps[index]
            switch step {
            case .gap, .closes:
                return member
            case .command(let command):
                index += 1
                if member.body == nil {
                    member.body = .command(command)
                } else {
                    // The `done` of a loop, with its redirects.
                    member.asides.append(Tree.List(chains: [Tree.Chain(first: [Tree.Member(body: .command(command))])]))
                }
            case .opens(let scope):
                index += 1
                let inner = list()
                if index < steps.count, case .closes = steps[index] { index += 1 } else { isWhole = false }
                switch scope {
                case .aside: member.asides.append(inner)
                case .group: member.body = .group(inner)
                case .subshell: member.body = .subshell(inner)
                }
            case .word(let word):
                guard closer == nil else {
                    // `then`, `fi`, … with a command before it and no gap.
                    isWhole = false
                    index += 1
                    continue
                }
                index += 1
                switch word {
                case .not:
                    member.isNegated.toggle()
                case .coproc:
                    member.body = .subshell(Tree.List(chains: [Tree.Chain(first: [self.member()])]))
                    return member
                case .function(let name):
                    member.body = .function(name, self.member())
                    return member
                default:
                    member.body = compound(word)
                }
            }
        }
        return member
    }

    private mutating func compound(_ word: ShellStructureWord) -> Tree.Body? {
        switch word {
        case .if:
            var branches: [(condition: Tree.List, body: Tree.List)] = []
            var otherwise: Tree.List?
            repeat {
                let condition = list()
                expects(.then)
                branches.append((condition, list()))
            } while takes(.elif)
            if takes(.else) { otherwise = list() }
            expects(.fi)
            return .conditional(branches, otherwise: otherwise)
        case .while, .until, .for:
            let condition = list()
            expects(.do)
            let body = list()
            expects(.done)
            return .loop(condition: condition, body: body, until: word == .until)
        case .case:
            // A pattern of several (`a|b)`) leaves pieces before its arm.
            var arms = [list()]
            while takes(.arm) { arms.append(list()) }
            expects(.esac)
            return .cases(arms)
        case .then, .elif, .else, .fi, .do, .done, .arm, .esac, .not, .coproc, .function:
            return nil
        }
    }
}
