import Foundation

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

    /// Patterns built from a command's words are compiled once too
    /// (`ICUPatternEngine.cachedCompile`): one command makes hundreds of
    /// these calls with the same patterns.
    init(_ pattern: String) {
        self.pattern = pattern
        compiled = Result { () throws(PatternCompileError) in try ICUPatternEngine.cachedCompile(pattern) }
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
    /// Not `Range(_:in:)`: that is nil for a match that ends inside a
    /// character ("\r" of "\r\n", a letter before its accent), and a lost
    /// match here is a lost stop.
    func firstRange(in text: String) throws(PatternCompileError) -> Range<String.Index>? {
        guard let found = try firstMatch(in: text)?.range else { return nil }
        let start = text.utf16.index(text.startIndex, offsetBy: found.location)
        return start..<text.utf16.index(start, offsetBy: found.length)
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
            ("wideParameter", wideParameter),
            ("nodeCopies", CallPattern.nodeCopies.regex),
            ("nodeOpen", CallPattern.nodeOpen.regex),
            ("nodeWriters", CallPattern.nodeWriters.regex),
            ("secretPaths", ProgramSecretRead.secretPaths),
            ("rvConfigFolder", ProgramSecretRead.rvConfigFolder),
            ("pythonFunctions", CallPattern.pythonFunctions.regex),
            ("pythonMethods", CallPattern.pythonMethods.regex),
            ("rubyOpen", CallPattern.rubyOpen.regex),
        ]
    }
}
