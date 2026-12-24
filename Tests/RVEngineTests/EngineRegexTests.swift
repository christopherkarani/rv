import Foundation
import Testing
@testable import RVEngine

/// rv's own regexes compile, and one that does not can't read as "nothing
/// found", as `range(of:options: .regularExpression)` did in `matches`.
@Suite struct EngineRegexTests {
    @Test(arguments: EngineRegex.catalog.map(\.name))
    func everyStaticPatternCompiles(_ name: String) throws {
        let entry = try #require(EngineRegex.catalog.first { $0.name == name })
        #expect(throws: Never.self) { try entry.regex.regex() }
    }

    @Test func catalogNamesAreUnique() {
        let names = EngineRegex.catalog.map(\.name)
        #expect(Set(names).count == names.count)
    }

    @Test func brokenPatternThrowsItsTypedError() {
        #expect(throws: PatternCompileError.self) { try EngineRegex("(unclosed").matches(in: "unclosed") }
        #expect(throws: PatternCompileError.self) { try EngineRegex("(unclosed").firstRange(in: "unclosed") }
        #expect(throws: PatternCompileError.self) { try EngineRegex("(unclosed").replacing(in: "x", with: "y") }
    }

    @Test func brokenPatternTakesTheAnswerTheCallerNames() {
        let broken = EngineRegex("[")
        #expect(broken.isMatched(in: "anything", whenBroken: true))
        #expect(broken.isMatched(in: "anything", whenBroken: false) == false)
        #expect(broken.replacingOrKeeping(in: "kept as is", with: "") == "kept as is")
    }

    @Test func suspectProgramMatcherCountsABrokenPatternAsAMatch() {
        #expect(matches("print(1)", pattern: "(unclosed"))
        #expect(matches("print(1)", pattern: #"\bsystem\s*\("#) == false)
    }

    @Test func workingPatternAnswersAsBefore() throws {
        #expect(try EngineRegex.shiftWord.firstMatch(in: "shift; echo") != nil)
        #expect(try EngineRegex.shiftWord.firstMatch(in: "shifty") == nil)
        #expect(try EngineRegex.numberArithmetic.replacing(in: #"$((5+1))p"#, with: "1") == "1p")
        #expect(EngineRegex.perlBlockEval.replacingOrKeeping(in: "eval { 1 }", with: "{") == "{ 1 }")
    }
}
