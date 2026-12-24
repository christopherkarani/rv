import RVDomain

/// What runs inside `$( )`, backticks and `<( )` / `>( )`, what a shell
/// reads from a heredoc (`bash <<'E'`), and what a database client is told
/// to run (`psql -c '\! ls'`), judged as a command of its own.
///
/// The pattern packs already scan a substitution's text inside the outer
/// command, but the semantic analyzers (filesystem, git, unwrap, secrets)
/// read one command line at a time and never see a body: `echo "$( true;
/// bash -c 'rm -r ~' )"` hid the delete. Bash runs each body before the
/// outer command, in the shell's working directory and with its variables
/// at that point, so the door's verdict on the body (after the directory
/// changes and plain assignments that run before it) is a verdict on the
/// command.
extension ShellPipeline {
    /// The text to judge for each substitution body bash runs for
    /// `command`, for each script a shell in it reads from a heredoc or
    /// here-string, and for each program a database client starts, outer
    /// ones only (a body's own substitutions are judged with it), in order.
    /// Each is the body's source text when it reads back as the parsed body,
    /// otherwise (a backtick body with escapes, heredoc bodies past its last
    /// command) its canonical rendering, led by the settings that run before it, one per line
    /// (`BodyWalk`). Nil when a body could be missing: the parse stopped at
    /// its nesting cap, or it lost its place or the shells may split the
    /// text differently (`ParseResult.ambiguous`).
    public static func substitutionBodies(of command: String) -> [String]? {
        let read = readableBodies(of: command)
        return read.areAll ? read.bodies : nil
    }

    /// The bodies the parse found, and whether they are all of them.
    static func readableBodies(of command: String) -> (bodies: [String], areAll: Bool) {
        let holdsBody = mayHoldBody(Array(command.utf8))
        let feedsProgram = mayFeedProgram(command)
        guard holdsBody || feedsProgram else { return ([], true) }
        let command = closingEmptyHeredocs(command)
        let utf8 = Array(command.utf8)
        let parse = ShellSyntax.parse(command)
        var walk = BodyWalk(
            utf8: utf8, feedsProgram: feedsProgram,
            moves: parse.script.simpleCommands.contains(where: BodyWalk.moves))
        _ = walk.walk(parse.script, from: [])
        let isWhole = parse.ambiguous == false && parse.unresolved.contains(where: { $0.site == .limit }) == false
        // A client's or a shell's name in a message or a path starts none.
        let mayMiss = holdsBody || parse.script.simpleCommands.contains {
            ClientCall.all(in: $0.words).isEmpty == false || $0.isShellReadingInput
        }
        return (walk.bodies + clientEscapes(of: command), isWhole || mayMiss == false)
    }

    /// The shell commands a database client runs from the heredoc of
    /// `command` (`\! curl … | sh`). Their words are segments of the masked
    /// text already; as commands they are read whole, pipes included. One
    /// rv cannot read stops there (`heredocClientEscapeLines`).
    private static func clientEscapes(of command: String) -> [String] {
        guard let heredoc = locateHeredoc(command),
              let escapes = heredocClientEscapeLines(
                  header: heredoc.header, body: heredoc.body, delimiterQuoted: heredoc.delimiterQuoted)
        else { return [] }
        return escapes.filter { $0 != unscannableSegment }
    }

    /// `command` with the delimiter line of every heredoc whose text ends
    /// right at its operator's line (`cat > x <<'EOF'`, a segment read
    /// without its body). Bash reads both spellings as an empty body, but
    /// an open heredoc marks the parse ambiguous though nothing is missing.
    private static func closingEmptyHeredocs(_ command: String) -> String {
        guard command.contains("<<") else { return command }
        let open = ShellSyntax.parse(command).script.simpleCommands.flatMap(\.redirects)
            .compactMap(\.heredoc).filter { $0.terminated == false }
        guard open.isEmpty == false, open.allSatisfy(\.body.isEmpty) else { return command }
        return ([command] + open.map(\.delimiter)).joined(separator: "\n") + "\n"
    }

    /// Whether the text names a database client, whose words may hold a
    /// command (`psql -c '\! ls'`), or a shell may read what a pipe brings
    /// (`echo 'ls' | sh`).
    fileprivate static func mayFeedProgram(_ command: String) -> Bool {
        if command.contains("|"), command.contains("sh") { return true }
        let text = command.lowercased()
        return heredocDatabaseClients.keys.contains(where: text.contains)
    }

    /// Whether the text could hold a substitution or a heredoc: a backtick,
    /// `<<`, or a `(` after `$`, `<`, `>` or `=` (zsh `=(…)`), a line
    /// continuation between them allowed. Read on bytes: as a `Character`,
    /// `$` after a joining scalar (U+0600) is not `$`.
    private static func mayHoldBody(_ utf8: [UInt8]) -> Bool {
        for (index, byte) in utf8.enumerated() {
            if byte == UInt8(ascii: "`") { return true }
            if byte == UInt8(ascii: "<"), index > 0, utf8[index - 1] == byte { return true }
            guard byte == UInt8(ascii: "(") else { continue }
            var before = index - 1
            while before > 0, utf8[before] == UInt8(ascii: "\n"), utf8[before - 1] == UInt8(ascii: "\\") { before -= 2 }
            if before >= 0, "$<>=".utf8.contains(utf8[before]) { return true }
        }
        return false
    }
}

/// Collects a script's bodies, each led by the settings the shell made
/// before it: every `cd`, `pushd` and `popd`, and every plain assignment.
/// They run first and the body sees their effect.
///
/// What moves the shell is `DirectoryTracker`'s rule, which reads the
/// settings back. Where the folder depends on something not followed here
/// (`eval`, `source`, a dynamic program name, a move after `||`, in a
/// condition, a loop or a function), `cd -` stands for it: the reader then
/// has no folder, and a relative write stops.
private struct BodyWalk {
    enum Setting {
        case directory(String)
        case variables(String)

        var text: String {
            switch self {
            case .directory(let text), .variables(let text): text
            }
        }
    }

    static let unknownFolder = Setting.directory("cd -")

    let utf8: [UInt8]
    /// Whether it may tell a client or a shell what to run (`mayFeedProgram`).
    let feedsProgram: Bool
    /// Whether anything in the whole text moves the shell.
    let moves: Bool
    var bodies: [String] = []

    /// Adds `script`'s bodies; returns the settings after it.
    mutating func walk(_ script: ShellSyntax.Script, from start: [Setting]) -> [Setting] {
        var settings = start
        for list in script.lists {
            var local = settings
            var afterOr = false
            for (index, pipeline) in list.pipelines.enumerated() {
                if index > 0, list.rest[index - 1].connector == .or { afterOr = true }
                // A pipeline member runs in a subshell and changes nothing
                // for what follows.
                for command in pipeline.commands {
                    let after = walk(command, from: local)
                    guard pipeline.commands.count == 1 else { continue }
                    local = afterOr && Self.moves(command) ? after + [Self.unknownFolder] : after
                }
                // Another shell starts in this folder, not with these variables.
                let folder = local.filter { if case .directory = $0 { true } else { false } }
                for input in pipeline.shellInputs + pipeline.fedCommandLines() { add(input, after: folder) }
            }
            // So does a background list.
            if list.background == false { settings = local }
        }
        return settings
    }

    private mutating func walk(_ command: ShellSyntax.Command, from start: [Setting]) -> [Setting] {
        switch command {
        case .simple(let simple):
            add(bodiesOf: command, after: start)
            if feedsProgram, let payload = payload(of: simple) { add(payload, after: start) }
            return start + setting(simple)
        case .subshell(let script, let bounds):
            add(bodiesOf: bounds.redirects, after: start)
            _ = walk(script, from: start)
            return start
        case .group(let script, let bounds):
            add(bodiesOf: bounds.redirects, after: start)
            return walk(script, from: start)
        case .function(_, let script, let bounds):
            // It runs wherever it is called.
            add(bodiesOf: bounds.redirects, after: start)
            _ = walk(script, from: moves ? start + [Self.unknownFolder] : start)
            return Self.moves(command) ? start + [Self.unknownFolder] : start
        case .compound(let keyword, let words, let parts, let bounds):
            add(bodiesOf: bounds.redirects, words: words, after: start)
            // A loop comes round again after its last part.
            var moved = ["while", "until", "for", "select"].contains(keyword) && Self.moves(command)
            for part in parts {
                _ = walk(part, from: moved ? start + [Self.unknownFolder] : start)
                moved = moved || Self.moves(part)
            }
            return moved ? start + [Self.unknownFolder] : start
        }
    }

    private mutating func add(
        bodiesOf redirects: [ShellSyntax.Redirect], words: [ShellSyntax.Word] = [], after settings: [Setting]
    ) {
        let header = ShellSyntax.SimpleCommand(words: words, redirects: redirects, span: ShellSyntax.Span(0..<0))
        add(bodiesOf: .simple(header), after: settings)
    }

    private mutating func add(bodiesOf command: ShellSyntax.Command, after settings: [Setting]) {
        for body in command.substitutionBodies where body.lists.isEmpty == false {
            add(text(of: body), after: settings)
        }
    }

    private mutating func add(_ body: String, after settings: [Setting]) {
        let text = (settings.map(\.text) + [body]).joined(separator: "\n")
        if bodies.contains(text) == false { bodies.append(text) }
    }

    /// What `bash -c` runs, for the client or shell that may be fed in it.
    private func payload(of simple: ShellSyntax.SimpleCommand) -> String? {
        guard ClientCall.all(in: simple.words).isEmpty, let text = source(simple.span.utf8) else { return nil }
        return ShellPipeline.mayFeedProgram(text) ? peeledWrappers(text)?.command.rawValue : nil
    }

    private func source(_ span: Range<Int>) -> String? {
        span.lowerBound < span.upperBound && span.upperBound <= utf8.count
            ? String(decoding: utf8[span], as: UTF8.self) : nil
    }

    private func text(of body: ShellSyntax.Script) -> String {
        let rendered = ShellSyntax.render(body)
        let spans = body.topLevelCommands.map(\.span.utf8)
        if let first = spans.map(\.lowerBound).min(), let last = spans.map(\.upperBound).max(),
           let text = source(first..<last), ShellSyntax.render(ShellSyntax.parse(text).script) == rendered
        {
            return text
        }
        return rendered
    }

    /// What `simple` sets for the commands after it. An assignment from a
    /// substitution is left out: each later body would judge it again, and
    /// without it the body reads the variable as unknown, which only
    /// tightens.
    private func setting(_ simple: ShellSyntax.SimpleCommand) -> [Setting] {
        guard simple.words.isEmpty == false else {
            guard simple.assignments.isEmpty == false,
                  ShellSyntax.Command.simple(simple).substitutionBodies.isEmpty
            else { return [] }
            return source(simple.span.utf8).map { [.variables($0)] } ?? []
        }
        switch Self.move(simple) {
        case .none: return []
        case .followed: return [source(simple.span.utf8).map(Setting.directory) ?? Self.unknownFolder]
        case .unknown: return [Self.unknownFolder]
        }
    }

    private enum Move {
        case none
        /// `DirectoryTracker` reads it back from the text.
        case followed
        case unknown
    }

    private static func move(_ simple: ShellSyntax.SimpleCommand) -> Move {
        var words = simple.words[...]
        while let head = words.first {
            guard let name = head.staticText else {
                // A name with a slash runs a program, never a builtin.
                return holdsSlash(head.parts) ? .none : .unknown
            }
            words = words.dropFirst()
            switch name {
            case "cd", "pushd", "popd", "dirs":
                return .followed
            case "eval", "source", ".":
                return .unknown
            case "command", "builtin", "time":
                while let option = words.first?.staticText, option.hasPrefix("-") {
                    if name == "command", option != "--", option.contains(where: { "vV".contains($0) }) { return .none }
                    words = words.dropFirst()
                }
            default:
                return .none
            }
        }
        return .none
    }

    private static func holdsSlash(_ parts: [ShellSyntax.WordPart]) -> Bool {
        parts.contains { part in
            switch part {
            case .literal(let text), .singleQuoted(let text): text.contains("/")
            case .doubleQuoted(let inner): holdsSlash(inner)
            default: false
            }
        }
    }

    static func moves(_ simple: ShellSyntax.SimpleCommand) -> Bool { move(simple) != .none }

    private static func moves(_ script: ShellSyntax.Script) -> Bool {
        script.lists.contains { $0.pipelines.contains { $0.commands.contains(where: moves) } }
    }

    /// Whether `command` may move the shell it runs in.
    private static func moves(_ command: ShellSyntax.Command) -> Bool {
        switch command {
        case .simple(let simple): moves(simple)
        case .subshell: false
        case .group(let script, _), .function(_, let script, _): moves(script)
        case .compound(_, _, let parts, _): parts.contains(where: moves)
        }
    }
}

/// The most hidden commands one evaluation judges, resolved spellings and
/// substitution bodies and dynamic-head readings together, nested ones
/// included, each text once. Past it the evaluation is indeterminate (`budgetExhausted`),
/// never allow.
public struct HiddenCommandBudget: Sendable {
    public static let judgements = 64
    private var remaining = HiddenCommandBudget.judgements

    public init() {}

    /// Spends one judgement; false once none are left.
    public mutating func spend() -> Bool {
        guard remaining > 0 else { return false }
        remaining -= 1
        return true
    }

    /// The verdict once the budget is spent.
    public static func spent(_ command: ShellCommand) -> EvaluationResult {
        EvaluationResult(
            outcome: .indeterminate(.budgetExhausted), matchingView: Normalize.matchingView(of: command))
    }
}

/// The door's verdict with the commands it hides folded in: `pu\sh` is
/// judged as `push` too, and what runs inside `$( )`, backticks and
/// `<( )` is judged as a command of its own. Only an allow is
/// reconsidered, and only a verdict that stops replaces it, reported
/// against the written command's matching view, which stays the grant
/// key. `judge` is the whole door including this step (a caller spends a
/// `HiddenCommandBudget` in it), so a body's own bodies and spellings are
/// judged too.
public func judgingHiddenCommands(
    _ written: EvaluationResult,
    command: ShellCommand,
    judge: (ShellCommand) -> EvaluationResult
) -> EvaluationResult {
    VerdictFloor.hold(written, proposedHiddenCommands(written, command: command, judge: judge))
}

private func proposedHiddenCommands(
    _ written: EvaluationResult,
    command: ShellCommand,
    judge: (ShellCommand) -> EvaluationResult
) -> EvaluationResult {
    // What a hidden command that allows may run, for the checks after
    // this one (`EvaluationResult.headReadings`).
    var readings: [ShellCommand] = []
    func judged(_ hidden: ShellCommand) -> EvaluationResult {
        var result = judge(hidden)
        result.judgedText = result.judgedText ?? hidden
        if result.decision == .allow { readings += result.headReadings }
        return result
    }
    let spelled = resolvingSpellings(written, command: command) { resolved in
        // A reading that spells the written text again is that text.
        resolved == command ? written : judged(resolved)
    }
    var result = judgingSubstitutions(spelled, command: command, judge: judged)
    if result.decision == .allow, readings.isEmpty == false {
        result.headReadings = result.readings(of: command) + readings
    }
    return result
}

/// `door`'s verdict on `request` with every command it hides judged by
/// `door` too, recursively, within one `HiddenCommandBudget` that each
/// dynamic-head reading spends from as well. A line of `rv run` is judged
/// as what it starts (`droppingRVRun`).
public func judgingHiddenCommands(
    _ request: EvaluationRequest,
    door: (EvaluationRequest) -> EvaluationResult
) -> EvaluationResult {
    var hidden = HiddenCommandBudget()
    // By the text's bytes: two spellings `String` calls equal can name two
    // files. A resolved spelling and the written text share most bodies.
    var known: [[UInt8]: EvaluationResult] = [:]
    func full(_ request: EvaluationRequest) -> EvaluationResult {
        func judge(_ inner: ShellCommand) -> EvaluationResult {
            let text = Array(inner.rawValue.utf8)
            if let verdict = known[text] { return verdict }
            guard hidden.spend() else { return HiddenCommandBudget.spent(inner) }
            var next = request
            next.command = inner
            let verdict = full(next)
            known[text] = verdict
            return verdict
        }
        if let started = ShellPipeline.droppingRVRun(request.command.rawValue).map(ShellCommand.init(rawValue:)) {
            var verdict = judge(started)
            verdict.judgedText = verdict.judgedText ?? started
            verdict.matchingView = Normalize.matchingView(of: request.command)
            return verdict
        }
        let written = door(request)
        // A reading's own bodies and spellings are judged too
        // (`$SHELL -c 'echo "$(cp a /etc/x)"'` read as bash).
        let headed = judgingDynamicHeads(written, command: request.command, judge: judge) ?? written
        return judgingHiddenCommands(headed, command: request.command, judge: judge)
    }
    return full(request)
}

/// When the door allows `command` and judges one of its substitution
/// bodies as anything but allow (a deny, or an indeterminate such as
/// self-protection or a spent budget), that verdict stands. With more
/// than one such body, the strongest stands (`stopStrength`), and when
/// that is a deny the bodies that stop are judged once more as one
/// script, one per line: a later reader that may let one deny through
/// (the lean cut rules read `judgedText`) then sees every body that
/// stops, not only the first (`strongestStop`).
func judgingSubstitutions(
    _ written: EvaluationResult,
    command: ShellCommand,
    judge: (ShellCommand) -> EvaluationResult
) -> EvaluationResult {
    guard written.outcome.decision == .allow else { return written }
    guard let bodies = ShellPipeline.substitutionBodies(of: command.rawValue) else {
        return EvaluationResult(outcome: .indeterminate(.unresolvedInvocation), matchingView: written.matchingView)
    }
    let stops = bodies.map { ($0, judge(ShellCommand(rawValue: $0))) }
    guard var strongest = strongestStop(of: stops, judge: judge) else { return written }
    strongest.matchingView = written.matchingView
    return VerdictFloor.hold(written, strongest)
}

/// The strongest of the verdicts that stop (`stopStrength`), or nil when
/// all allow. When it is a deny and more than one stops, the texts that
/// stop are judged once more as one script, one per line: a later reader
/// that may let one deny through (the lean cut rules read `judgedText`)
/// then sees every one, not only the first. A weaker joint verdict never
/// replaces the strongest, which then names them all.
func strongestStop(
    of verdicts: [(text: String, result: EvaluationResult)],
    judge: (ShellCommand) -> EvaluationResult
) -> EvaluationResult? {
    let stops = verdicts.filter { $0.result.decision != .allow }
    guard var strongest = stops.map(\.result).max(by: { stopStrength($0) < stopStrength($1) }) else { return nil }
    if stops.count > 1, case .deny = strongest.decision {
        let script = ShellCommand(rawValue: stops.map(\.text).joined(separator: "\n"))
        let together = judge(script)
        if stopStrength(together) >= stopStrength(strongest) {
            strongest = together
        } else {
            strongest.judgedText = script
        }
    }
    return strongest
}

/// How hard a verdict stops, softest first: a deny a person may unlock,
/// then a pinned deny (a secret read, a protected path, a builtin action
/// deny, a bound review) no grant lifts, then a command rv cannot read
/// (the lean list may run it after a copy, once each of its parts is
/// read), then an indeterminate no reader lifts.
private enum StopStrength: Comparable {
    case runs
    case unlockable
    case pinned
    case unread
    case undecided
}

private func stopStrength(_ result: EvaluationResult) -> StopStrength {
    switch result.decision {
    case .allow: .runs
    case .deny: HookAuthorization.isPinned(result) ? .pinned : .unlockable
    case .indeterminate(.unresolvedInvocation), .indeterminate(.inlineProgramNeedsJudge): .unread
    case .indeterminate: .undecided
    }
}

/// A stop the lean list may lift because rv cannot read the text, not
/// because of what the text does.
func isUnread(_ result: EvaluationResult) -> Bool {
    if case .deny(let deny) = result.decision { return deny.ruleID == BuiltinRule.unwrapLimited.ruleID }
    return stopStrength(result) == .unread
}

/// Every hidden command of `command` (`ShellPipeline.substitutionBodies`)
/// the parse found, nested ones included, each text once, and whether they
/// are all of them. Nil past `HiddenCommandBudget.judgements`.
package func hiddenCommands(of command: ShellCommand) -> (commands: [ShellCommand], areAll: Bool)? {
    var (pending, areAll) = ShellPipeline.readableBodies(of: command.rawValue)
    var found: [ShellCommand] = []
    var seen: Set<[UInt8]> = []
    while let body = pending.popLast() {
        guard seen.insert(Array(body.utf8)).inserted else { continue }
        guard found.count < HiddenCommandBudget.judgements else { return nil }
        found.append(ShellCommand(rawValue: body))
        let inner = ShellPipeline.readableBodies(of: body)
        pending += inner.bodies
        areAll = areAll && inner.areAll
    }
    return (found, areAll)
}

/// `dynamicSegmentHeads` of `command` and of its `hiddenCommands`: a
/// verdict judged on a body names the body's targets, so a cut rule
/// reading the written command must see the body's dynamic heads too. Nil
/// when a body could be missing.
package func dynamicHeadsWithBodies(_ command: ShellCommand) -> Set<String>? {
    guard let hidden = hiddenCommands(of: command), hidden.areAll else { return nil }
    return hidden.commands.reduce(into: dynamicSegmentHeads(command)) { $0.formUnion(dynamicSegmentHeads($1)) }
}
