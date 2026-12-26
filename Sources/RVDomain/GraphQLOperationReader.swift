import Foundation

/// What a GraphQL request asks for, read without running it: each
/// operation's type, name and root fields (the mutations it calls). Pure,
/// bounded and total, so it is safe to run on any body a caged agent sends.
public struct GraphQLRequestSummary: Equatable, Sendable {
    public enum OperationType: String, Sendable, Hashable {
        case query, mutation, subscription
    }

    /// How one argument of a root field is given.
    public enum ArgumentValue: Hashable, Sendable {
        /// Exactly `$name`: the value is `variables[name]` of the same batch item.
        case variable(String)
        /// Anything else: an inline literal (object, list, string, ...), or
        /// an argument given twice. Rules that need the value ask.
        case literal
    }

    /// One root field as called: its real name (not an alias) and how each
    /// argument is given.
    public struct RootField: Hashable, Sendable {
        public var name: String
        public var arguments: [String: ArgumentValue]

        public init(name: String, arguments: [String: ArgumentValue] = [:]) {
            self.name = name
            self.arguments = arguments
        }
    }

    public struct Operation: Equatable, Sendable {
        public var type: OperationType
        public var name: String?
        /// Root fields in order, fragments at the root resolved.
        public var fields: [RootField]
        /// A root field whose name could not be resolved (a spread of a
        /// fragment the document does not define).
        public var unresolvedSpread: Bool
        /// The `variables` of the batch item this operation came from, the
        /// only ones its `$name` arguments can mean.
        public var variables: JSONValue?

        /// Root field names (not aliases), in order: `mergePullRequest`, `createRef`, ...
        public var rootFields: [String] { fields.map(\.name) }

        public init(type: OperationType, name: String?, rootFields: [String], unresolvedSpread: Bool = false) {
            self.init(type: type, name: name, fields: rootFields.map { RootField(name: $0) }, unresolvedSpread: unresolvedSpread)
        }

        public init(
            type: OperationType, name: String?, fields: [RootField], unresolvedSpread: Bool = false, variables: JSONValue? = nil
        ) {
            self.type = type
            self.name = name
            self.fields = fields
            self.unresolvedSpread = unresolvedSpread
            self.variables = variables
        }
    }

    /// Every operation in every document of the request. The server runs
    /// only the one `operationName` picks, but reading them all means a
    /// misread name can only make the summary stricter.
    public var operations: [Operation]
    /// The first batch item's `variables`, as sent. Rules read
    /// ``Operation/variables`` instead: each batch item has its own.
    public var variables: JSONValue?

    public enum Failure: Error, Equatable, Sendable {
        case tooLarge
        /// Not a JSON object (or array of them) with a string `query`.
        case notGraphQLJSON
        /// The query text does not lex or parse.
        case syntax
        /// More tokens, nesting or fragment depth than the bounds allow.
        case tooComplex
    }

    public static let maximumBodyBytes = 1024 * 1024
    static let maximumTokens = 200_000
    static let maximumDepth = 256
    static let maximumFragmentDepth = 16
    /// Root selections read per document once its fragments are spread. A
    /// few fragments that each spread the next ten times would otherwise
    /// multiply into millions.
    static let maximumResolvedSelections = 10_000
    static let maximumBatch = 32

    public init(operations: [Operation], variables: JSONValue? = nil) {
        self.operations = operations
        self.variables = variables
    }

    /// Reads a GraphQL-over-HTTP POST body: `{"query": ..., "variables": ...}`
    /// or an array of those (batched).
    public static func parse(body: some Collection<UInt8>) -> Result<GraphQLRequestSummary, Failure> {
        guard body.count <= maximumBodyBytes else { return .failure(.tooLarge) }
        let data = Data(body)
        // Two `query` keys could be read differently by rv and the server.
        guard JSONDuplicateKeys.allObjectKeysDistinct(data),
            let object = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return .failure(.notGraphQLJSON) }
        let items: [JSONValue]
        if case .array(let array) = object {
            guard (1...maximumBatch).contains(array.count) else { return .failure(.notGraphQLJSON) }
            items = array
        } else {
            items = [object]
        }
        var summary = GraphQLRequestSummary(operations: [])
        for item in items {
            guard let query = item["query"]?.string else { return .failure(.notGraphQLJSON) }
            let variables = item["variables"].flatMap { $0.isNull ? nil : $0 }
            switch parse(query: query) {
            case .failure(let failure): return .failure(failure)
            case .success(let operations):
                summary.operations += operations.map {
                    var operation = $0
                    operation.variables = variables
                    return operation
                }
            }
            if summary.variables == nil { summary.variables = variables }
        }
        return .success(summary)
    }

    /// Reads one GraphQL document's executable definitions.
    public static func parse(query: String) -> Result<[Operation], Failure> {
        var lexer = GraphQLLexer(Array(query.utf8))
        var tokens: [GraphQLToken] = []
        while true {
            guard tokens.count < maximumTokens else { return .failure(.tooComplex) }
            switch lexer.next() {
            case nil: return .failure(.syntax)
            case .end?:
                var reader = GraphQLDocumentReader(tokens: tokens)
                return reader.operations()
            case let token?:
                tokens.append(token)
            }
        }
    }
}

enum GraphQLToken: Equatable {
    case name(String)
    case punctuator(UInt8)
    case spread
    /// Strings and numbers: their content never matters for a summary.
    case value
    case end
}

/// GraphQL lexer (October 2021 spec), over UTF-8 bytes. Returns nil on a
/// lexical error.
struct GraphQLLexer {
    let bytes: [UInt8]
    var index = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
        // A leading byte-order mark is ignored.
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { index = 3 }
    }

    mutating func next() -> GraphQLToken? {
        skipIgnored()
        guard index < bytes.count else { return .end }
        let byte = bytes[index]
        if "!$&()=:@[]{}|".utf8.contains(byte) {
            index += 1
            return .punctuator(byte)
        }
        if byte == UInt8(ascii: ".") {
            guard index + 2 < bytes.count, bytes[index + 1] == byte, bytes[index + 2] == byte else { return nil }
            index += 3
            return .spread
        }
        if Self.isNameStart(byte) {
            let start = index
            while index < bytes.count, Self.isNameContinue(bytes[index]) { index += 1 }
            return .name(String(decoding: bytes[start..<index], as: UTF8.self))
        }
        if byte == UInt8(ascii: "-") || Self.isDigit(byte) {
            index += 1
            while index < bytes.count, Self.isNumberByte(bytes[index]) { index += 1 }
            return .value
        }
        if byte == UInt8(ascii: "\"") {
            return string() ? .value : nil
        }
        return nil
    }

    private mutating func string() -> Bool {
        let quote = UInt8(ascii: "\"")
        if index + 2 < bytes.count, bytes[index + 1] == quote, bytes[index + 2] == quote {
            index += 3
            while index < bytes.count {
                if bytes[index] == UInt8(ascii: "\\"), bytes[index...].starts(with: Array(#"\""""#.utf8)) {
                    index += 4
                } else if bytes[index...].starts(with: [quote, quote, quote]) {
                    index += 3
                    return true
                } else {
                    index += 1
                }
            }
            return false
        }
        index += 1
        while index < bytes.count {
            let byte = bytes[index]
            if byte == quote {
                index += 1
                return true
            }
            if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") { return false }
            index += byte == UInt8(ascii: "\\") ? 2 : 1
        }
        return false
    }

    private mutating func skipIgnored() {
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\n")
                || byte == UInt8(ascii: "\r") || byte == UInt8(ascii: ",")
            {
                index += 1
            } else if byte == UInt8(ascii: "#") {
                while index < bytes.count, bytes[index] != UInt8(ascii: "\n"), bytes[index] != UInt8(ascii: "\r") {
                    index += 1
                }
            } else {
                return
            }
        }
    }

    static func isNameStart(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "_") || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
    }

    static func isNameContinue(_ byte: UInt8) -> Bool { isNameStart(byte) || isDigit(byte) }

    static func isDigit(_ byte: UInt8) -> Bool { byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") }

    static func isNumberByte(_ byte: UInt8) -> Bool {
        isDigit(byte) || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "e") || byte == UInt8(ascii: "E")
            || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "-")
    }
}

/// Reads definitions from tokens. Only the root selection set of each
/// definition is interpreted; everything nested is skipped by bracket
/// counting, so cost is linear in the token count.
struct GraphQLDocumentReader {
    let tokens: [GraphQLToken]
    var index = 0
    /// Inline fragments went past `maximumFragmentDepth`: too complex, not a syntax error.
    private var isTooDeep = false

    /// A root selection: a field name, a named spread, or an inline fragment's selections.
    indirect enum RootSelection {
        case field(GraphQLRequestSummary.RootField)
        case spread(String)
        case inline([RootSelection])
    }

    init(tokens: [GraphQLToken]) {
        self.tokens = tokens
    }

    mutating func operations() -> Result<[GraphQLRequestSummary.Operation], GraphQLRequestSummary.Failure> {
        var operations: [(GraphQLRequestSummary.OperationType, String?, [RootSelection])] = []
        var fragments: [String: [RootSelection]] = [:]
        while index < tokens.count {
            switch tokens[index] {
            case .punctuator(UInt8(ascii: "{")):
                guard let selections = rootSelections() else { return .failure(rootFailure) }
                operations.append((.query, nil, selections))
            case .name("fragment"):
                index += 1
                guard case .name(let name) = peek(), name != "on" else { return .failure(.syntax) }
                index += 1
                guard case .name("on") = peek() else { return .failure(.syntax) }
                index += 1
                guard case .name = peek() else { return .failure(.syntax) }
                index += 1
                guard skipDirectives(), let selections = rootSelections() else { return .failure(rootFailure) }
                // A duplicate fragment name is a validation error upstream;
                // keep both readings by merging.
                fragments[name, default: []] += selections
            case .name(let keyword):
                guard let type = GraphQLRequestSummary.OperationType(rawValue: keyword) else {
                    // Type-system definitions are not executable; GitHub
                    // rejects them. Refuse rather than guess.
                    return .failure(.syntax)
                }
                index += 1
                var name: String?
                if case .name(let found) = peek() {
                    name = found
                    index += 1
                }
                if peek() == .punctuator(UInt8(ascii: "(")) {
                    guard skipBalanced() else { return .failure(.syntax) }
                }
                guard skipDirectives(), let selections = rootSelections() else { return .failure(rootFailure) }
                operations.append((type, name, selections))
            default:
                return .failure(.syntax)
            }
        }
        guard operations.isEmpty == false else { return .failure(.syntax) }
        var result: [GraphQLRequestSummary.Operation] = []
        var budget = GraphQLRequestSummary.maximumResolvedSelections
        for (type, name, selections) in operations {
            var fields: [GraphQLRequestSummary.RootField] = []
            var unresolved = false
            guard Self.resolve(
                selections, fragments: fragments, depth: 0, budget: &budget, into: &fields, unresolved: &unresolved)
            else { return .failure(.tooComplex) }
            result.append(.init(type: type, name: name, fields: fields, unresolvedSpread: unresolved))
        }
        return .success(result)
    }

    static func resolve(
        _ selections: [RootSelection], fragments: [String: [RootSelection]], depth: Int, budget: inout Int,
        into fields: inout [GraphQLRequestSummary.RootField], unresolved: inout Bool
    ) -> Bool {
        guard depth <= GraphQLRequestSummary.maximumFragmentDepth else { return false }
        for selection in selections {
            guard budget > 0 else { return false }
            budget -= 1
            switch selection {
            case .field(let field):
                fields.append(field)
            case .spread(let name):
                guard let fragment = fragments[name] else {
                    unresolved = true
                    continue
                }
                guard resolve(
                    fragment, fragments: fragments, depth: depth + 1, budget: &budget, into: &fields, unresolved: &unresolved)
                else { return false }
            case .inline(let inner):
                guard resolve(
                    inner, fragments: fragments, depth: depth + 1, budget: &budget, into: &fields, unresolved: &unresolved)
                else { return false }
            }
        }
        return true
    }

    private func peek() -> GraphQLToken? { index < tokens.count ? tokens[index] : nil }

    private var rootFailure: GraphQLRequestSummary.Failure { isTooDeep ? .tooComplex : .syntax }

    /// `{ selection* }` at the current token; nil on a syntax error, or
    /// (with `isTooDeep`) when inline fragments nest past
    /// `maximumFragmentDepth`, the most a request may use anyway. This reads
    /// by calling itself, and 256 levels ran a debug build out of the 512 KB
    /// stack macOS gives a concurrency thread.
    private mutating func rootSelections(depth: Int = 0) -> [RootSelection]? {
        guard depth <= GraphQLRequestSummary.maximumFragmentDepth else {
            isTooDeep = true
            return nil
        }
        guard peek() == .punctuator(UInt8(ascii: "{")) else { return nil }
        index += 1
        var selections: [RootSelection] = []
        while true {
            switch peek() {
            case nil:
                return nil
            case .punctuator(UInt8(ascii: "}"))?:
                index += 1
                return selections.isEmpty ? nil : selections
            case .spread?:
                index += 1
                if case .name(let name) = peek(), name != "on" {
                    index += 1
                    guard skipDirectives() else { return nil }
                    selections.append(.spread(name))
                    continue
                }
                // Inline fragment: optional `on Type`, directives, then a selection set.
                if case .name("on") = peek() {
                    index += 1
                    guard case .name = peek() else { return nil }
                    index += 1
                }
                guard skipDirectives(), let inner = rootSelections(depth: depth + 1) else { return nil }
                selections.append(.inline(inner))
            case .name(let first)?:
                index += 1
                var field = first
                if peek() == .punctuator(UInt8(ascii: ":")) {
                    index += 1
                    guard case .name(let real) = peek() else { return nil }
                    index += 1
                    field = real
                }
                var arguments: [String: GraphQLRequestSummary.ArgumentValue] = [:]
                if peek() == .punctuator(UInt8(ascii: "(")) {
                    guard let read = readArguments() else { return nil }
                    arguments = read
                }
                guard skipDirectives() else { return nil }
                if peek() == .punctuator(UInt8(ascii: "{")) {
                    guard skipBalanced() else { return nil }
                }
                selections.append(.field(.init(name: field, arguments: arguments)))
            default:
                return nil
            }
        }
    }

    /// `( name: value ... )` at the current token; nil on a syntax error.
    /// A value is recorded as a variable only when it is exactly `$name`.
    private mutating func readArguments() -> [String: GraphQLRequestSummary.ArgumentValue]? {
        guard peek() == .punctuator(UInt8(ascii: "(")) else { return nil }
        index += 1
        var arguments: [String: GraphQLRequestSummary.ArgumentValue] = [:]
        while true {
            switch peek() {
            case .punctuator(UInt8(ascii: ")"))?:
                index += 1
                return arguments.isEmpty ? nil : arguments
            case .name(let name)?:
                index += 1
                guard peek() == .punctuator(UInt8(ascii: ":")) else { return nil }
                index += 1
                let value: GraphQLRequestSummary.ArgumentValue
                switch peek() {
                case .punctuator(UInt8(ascii: "$"))?:
                    index += 1
                    guard case .name(let variable) = peek() else { return nil }
                    index += 1
                    value = .variable(variable)
                case .punctuator(UInt8(ascii: "["))?, .punctuator(UInt8(ascii: "{"))?:
                    guard skipBalanced() else { return nil }
                    value = .literal
                case .name?, .value?:
                    index += 1
                    value = .literal
                default:
                    return nil
                }
                // Given twice: a validation error upstream; never trust either.
                arguments[name] = arguments[name] == nil ? value : .literal
            default:
                return nil
            }
        }
    }

    /// `@name(args)?` repeated.
    private mutating func skipDirectives() -> Bool {
        while peek() == .punctuator(UInt8(ascii: "@")) {
            index += 1
            guard case .name = peek() else { return false }
            index += 1
            if peek() == .punctuator(UInt8(ascii: "(")) {
                guard skipBalanced() else { return false }
            }
        }
        return true
    }

    /// Skips from an opening `(`, `[` or `{` to its match, by counting.
    private mutating func skipBalanced() -> Bool {
        var stack: [UInt8] = []
        repeat {
            guard let token = peek() else { return false }
            index += 1
            if case .punctuator(let byte) = token {
                switch byte {
                case UInt8(ascii: "("): stack.append(UInt8(ascii: ")"))
                case UInt8(ascii: "["): stack.append(UInt8(ascii: "]"))
                case UInt8(ascii: "{"): stack.append(UInt8(ascii: "}"))
                case UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "}"):
                    guard stack.popLast() == byte else { return false }
                default: break
                }
                guard stack.count <= GraphQLRequestSummary.maximumDepth else { return false }
            }
        } while stack.isEmpty == false
        return true
    }
}
