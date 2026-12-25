import Foundation
import RVDomain

/// A regex rv writes itself: a literal, or a literal around text passed
/// through `NSRegularExpression.escapedPattern(for:)`. Patterns an agent
/// supplies (a `pkill` operand) go through `boundedRegexMatches` instead.
///
/// Nothing here is optional. A pattern that does not compile is a bug in
/// rv, and `EngineRegexTests` compiles every static one in `catalog`. At
/// run time each query either throws the typed compile error or takes the
/// answer a broken pattern gives (`whenBroken:`), so a broken pattern can
/// never read as "nothing found". `range(of:options: .regularExpression)`
/// reads it that way: `matches(_:pattern:)`, the interpreter scans' test for
/// a suspect program, would have called every program clean.
struct EngineRegex: Sendable {
    let pattern: String
    private let compiled: Result<ICUCompiledPattern, PatternCompileError>

    init(_ pattern: String) {
        self.pattern = pattern
        compiled = Result { () throws(PatternCompileError) in try ICUPatternEngine().compile(pattern) }
    }

    /// The compiled regex, or why it did not compile.
    func regex() throws(PatternCompileError) -> NSRegularExpression {
        try compiled.get().regex
    }

    /// Every match in `text`, in order.
    func matches(in text: String) throws(PatternCompileError) -> [NSTextCheckingResult] {
        try regex().matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    /// The first match in `text`, or nil when there is none.
    func firstMatch(in text: String) throws(PatternCompileError) -> NSTextCheckingResult? {
        try regex().firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    /// The range of the first match in `text`, or nil when there is none.
    func firstRange(in text: String) throws(PatternCompileError) -> Range<String.Index>? {
        try firstMatch(in: text).flatMap { Range($0.range, in: text) }
    }

    /// Whether `text` has a match; `whenBroken` when the pattern does not
    /// compile. Pass the answer that keeps the command checked.
    func isMatched(in text: String, whenBroken: Bool) -> Bool {
        do {
            return try firstMatch(in: text) != nil
        } catch {
            return whenBroken
        }
    }

    /// `text` with every match replaced by `template` (`$1` names a group).
    func replacing(in text: String, with template: String) throws(PatternCompileError) -> String {
        try regex().stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    /// `replacing(in:with:)`, or `text` unchanged when the pattern does not
    /// compile. Only for rewrites whose skipped form is read more strictly
    /// (the text keeps what the rewrite would have taken out of the scan).
    func replacingOrKeeping(in text: String, with template: String) -> String {
        do {
            return try replacing(in: text, with: template)
        } catch {
            return text
        }
    }
}

private let compiledPatterns = Locked<[String: EngineRegex]>([:])

extension EngineRegex {
    /// `EngineRegex(pattern)`, compiled once per process and kept. Only for
    /// patterns written in rv's source: one built around text from a command
    /// would grow the table without end.
    static func fixed(_ pattern: String) -> EngineRegex {
        if let known = compiledPatterns.withLock({ $0[pattern] }) { return known }
        let made = EngineRegex(pattern)
        compiledPatterns.withLock { $0[pattern] = made }
        return made
    }
}

extension EngineRegex {
    /// Every static pattern, so `EngineRegexTests` compiles them all. A new
    /// static or file-level `EngineRegex` goes here too: preflight's
    /// `engine-regex` check fails until it does.
    static var catalog: [(name: String, regex: EngineRegex)] {
        [
            ("allexport", allexport),
            ("arithmeticCommand", arithmeticCommand),
            ("arithmeticEvalCall", arithmeticEvalCall),
            ("arithmeticStep", arithmeticStep),
            ("assignmentWord", assignmentWord),
            ("bareParameter", bareParameter),
            ("bracedParameter", bracedParameter),
            ("caseArmPattern", caseArmPattern),
            ("dotCommand", dotCommand),
            ("flatArithmetic", flatArithmetic),
            ("functionKeywordHead", functionKeywordHead),
            ("functionParenHead", functionParenHead),
            ("groupCloseReadOn", groupCloseReadOn),
            ("hiddenAssignment", hiddenAssignment),
            ("lineNumberAssignment", lineNumberAssignment),
            ("literalForLoop", literalForLoop),
            ("numberArithmetic", numberArithmetic),
            ("numberAssignment", numberAssignment),
            ("numberAssignmentPiece", numberAssignmentPiece),
            ("numberLoopHeader", numberLoopHeader),
            ("perlBlockEval", perlBlockEval),
            ("plainArgument", plainArgument),
            ("positionalParameter", positionalParameter),
            ("pythonFromImport", pythonFromImport),
            ("pythonImportList", pythonImportList),
            ("pythonModuleAttribute", pythonModuleAttribute),
            ("pythonPlainImport", pythonPlainImport),
            ("redirectionWord", redirectionWord),
            ("rubyBareOpen", rubyBareOpen),
            ("rubyPlainRequire", rubyPlainRequire),
            ("rubyReadOnlyMode", rubyReadOnlyMode),
            ("sedRangeScript", sedRangeScript),
            ("setterWord", setterWord),
            ("shellFunctionHead", shellFunctionHead),
            ("shellName", shellName),
            ("shiftWord", shiftWord),
            ("spokenListComma", spokenListComma),
            ("spokenMark", spokenMark),
            ("wideParameter", wideParameter),
            ("nodeCopies", CallPattern.nodeCopies.regex),
            ("nodeOpen", CallPattern.nodeOpen.regex),
            ("nodeWriters", CallPattern.nodeWriters.regex),
            ("pythonFunctions", CallPattern.pythonFunctions.regex),
            ("pythonMethods", CallPattern.pythonMethods.regex),
            ("rubyOpen", CallPattern.rubyOpen.regex),
        ] + HardStopScan.catalog
    }
}
