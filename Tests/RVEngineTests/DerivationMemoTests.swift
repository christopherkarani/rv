import Testing
import RVDomain
@testable import RVEngine

/// What `DerivationMemo` saves, what it may hold, and what it must never mix up.
@Suite("Derivation memo")
struct DerivationMemoTests {
    private func judge(_ command: String) throws -> EvaluationResult {
        let world = try semanticsSampleWorld()
        return evaluateWithSemantics(
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
            packs: world.packs, engine: world.engine, compiled: world.compiled,
            patternBudget: PatternBudget(totalCPU: .seconds(600), perSearchCPU: .seconds(600), wallCeiling: .seconds(600)))
    }

    private static func chain(steps: Int) -> String {
        (0..<steps).map { "echo step\($0) && ls src/dir\($0)" }.joined(separator: " && ")
    }

    /// `tokenize` is where nearly every shell parse starts. Without the memo
    /// this chain parses the same few texts more than twenty times each.
    @Test func aChainParsesEachOfItsTextsOnce() throws {
        let command = Self.chain(steps: 20)
        let memo = Locked(DerivationMemo())
        let result = try DerivationMemo.$current.withValue(memo) { try judge(command) }
        #expect(result.decision == .allow)
        let held = memo.value
        #expect(held.tokens.derived == held.tokens.answers.count)
        #expect(held.sinks.derived == held.sinks.answers.count)
        #expect(held.heredocs.derived == held.heredocs.answers.count)
        // One text per segment and a few for the whole line.
        #expect(held.tokens.derived <= 40 + 20)
        #expect(held.tokens.asked > 10 * held.tokens.derived)

        let nothingKept = Locked(DerivationMemo(limits: .init(entries: 0)))
        #expect(try DerivationMemo.$current.withValue(nothingKept) { try judge(command) } == result)
        #expect(nothingKept.value.tokens.derived > 20 * held.tokens.derived)
    }

    /// Twice the chain is twice the parses, not four times.
    @Test func parsesGrowWithTheChainNotItsSquare() throws {
        func parses(_ steps: Int) throws -> Int {
            let memo = Locked(DerivationMemo())
            _ = try DerivationMemo.$current.withValue(memo) { try judge(Self.chain(steps: steps)) }
            return memo.value.tokens.derived
        }
        #expect(try parses(40) <= 2 * parses(20) + 4)
    }

    @Test func theBoundsHoldAndPastThemAnswersAreStillRight() throws {
        let command = Self.chain(steps: 20) + " && git reset --hard"
        let expected = try judge(command)
        for limits in [DerivationMemo.Limits(entries: 7), .init(bytes: 4_000), .init(entries: 0), .init(bytes: 0)] {
            let memo = Locked(DerivationMemo(limits: limits))
            #expect(try DerivationMemo.$current.withValue(memo) { try judge(command) } == expected)
            let held = memo.value
            #expect(held.entries <= limits.entries && held.bytes <= limits.bytes)
            let stored = held.tokens.answers.count + held.segments.answers.count + held.heredocs.answers.count
                + held.sinks.answers.count + held.views.answers.count
            #expect(stored == held.entries)
        }
    }

    /// 64 KB of one-letter words, each text a word shorter than the last, as
    /// nesting makes them: the shape that would grow a memo with the square
    /// of the command.
    @Test func aCommandCannotOutgrowTheBound() {
        let memo = Locked(DerivationMemo())
        DerivationMemo.$current.withValue(memo) {
            let text = String(repeating: "x ", count: 32_768)
            for cut in 0..<16 { _ = ShellPipeline.tokenize(String(text.dropFirst(cut * 2))) }
        }
        let held = memo.value
        #expect(held.bytes <= DerivationMemo.Limits().bytes)
        #expect(held.tokens.answers.count < 16, "the bound was never reached")
        #expect(held.tokens.asked == 16)
    }

    @Test func aMemoLastsOneEvaluation() {
        weak var seen: Locked<DerivationMemo>?
        #expect(DerivationMemo.current == nil)
        DerivationMemo.forOneEvaluation {
            seen = DerivationMemo.current
            #expect(seen != nil)
            DerivationMemo.forOneEvaluation { #expect(DerivationMemo.current === seen, "a door inside shares it") }
        }
        #expect(DerivationMemo.current == nil)
        #expect(seen == nil, "freed with its evaluation")
        DerivationMemo.forOneEvaluation { #expect(DerivationMemo.current?.value.entries == 0) }
    }

    /// `String` calls these two equal; the scans hand back byte positions.
    @Test func textsThatOnlyLookEqualAreAskedApart() throws {
        let composed = "cat > caf\u{E9} <<'EOF'\nx\nEOF", decomposed = "cat > cafe\u{301} <<'EOF'\nx\nEOF"
        #expect(composed == decomposed)
        let alone = [composed, decomposed].map { ShellPipeline.tokenize($0).map { Array($0.lexeme.utf8) } }
        #expect(alone[0] != alone[1])
        let offsets = [composed, decomposed].map { text in
            locateHeredoc(text)?.bodyRange.map { text.utf8.distance(from: text.startIndex, to: $0.lowerBound) }
        }
        #expect(offsets[0] != offsets[1])
        DerivationMemo.forOneEvaluation {
            #expect([composed, decomposed].map { ShellPipeline.tokenize($0).map { Array($0.lexeme.utf8) } } == alone)
            #expect([composed, decomposed].map { text in
                locateHeredoc(text)?.bodyRange.map { text.utf8.distance(from: text.startIndex, to: $0.lowerBound) }
            } == offsets)
        }
    }

    /// The folder and the reveal flag are part of the question.
    @Test func everyInputIsPartOfTheKey() throws {
        let line = "echo 'rm -rf x' | sh", folder = WorkingDirectory(validating: "/tmp/a")
        let quoted = "grep 'rm -rf /' notes.txt"
        let sinks = [nil, folder].map { peelExecutingSink(line, workingDirectory: $0) }
        let views = [false, true].map { ShellPipeline.deriveMatching(quoted, revealSearchOperands: $0) }
        #expect(sinks[0] != sinks[1])
        #expect(views[0] != views[1])
        DerivationMemo.forOneEvaluation {
            for _ in 0..<2 {
                #expect([nil, folder].map { peelExecutingSink(line, workingDirectory: $0) } == sinks)
                #expect([false, true].map { ShellPipeline.deriveMatching(quoted, revealSearchOperands: $0) } == views)
            }
        }
    }

    @Test func aMissingHeredocIsAnAnswerToo() {
        let memo = Locked(DerivationMemo())
        DerivationMemo.$current.withValue(memo) {
            for _ in 0..<3 { #expect(locateHeredoc("ls -la") == nil) }
        }
        #expect(memo.value.heredocs.derived == 1)
        #expect(memo.value.heredocs.asked == 3)
    }

    /// A search the clock cut short leaves nothing behind that a full
    /// evaluation reads as its answer.
    @Test func aSpentBudgetLeavesNoVerdictBehind() throws {
        let world = try semanticsSampleWorld()
        func door(_ budget: PatternBudget) -> EvaluationResult {
            evaluateWithSemantics(
                EvaluationRequest(
                    command: ShellCommand(rawValue: "cd /x && git reset --hard"), enabledPacks: dayOnePackIDs),
                packs: world.packs, engine: world.engine, compiled: world.compiled, patternBudget: budget)
        }
        let full = door(PatternBudget())
        guard case .deny = full.decision else {
            Issue.record("git reset --hard must deny, got \(full.decision)")
            return
        }
        DerivationMemo.forOneEvaluation {
            #expect(door(PatternBudget(totalCPU: .zero)).decision == .indeterminate(.budgetExhausted))
            #expect(door(PatternBudget()) == full)
        }
    }
}
