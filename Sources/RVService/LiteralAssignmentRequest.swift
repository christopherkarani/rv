import RVDomain
import RVEngine

extension EvaluationRequest {
    /// The request rv judges: its command with the variables the same
    /// command set to a literal written in place
    /// (`resolvingLiteralAssignments`), each loop over literal words written out
    /// once per word (`resolvingLiteralForLoops`), and a name set to a number written
    /// in place in its arithmetic (`resolvingArithmeticLiterals`), with the
    /// quotes in comments and escaped `\"` respelled (`resolvingQuotesForReaders`). The request as sent stays the one
    /// grants, the ledger and the copy-first step see.
    func literalsResolved(_ home: HomePath?) -> EvaluationRequest {
        var resolved = self
        // Arithmetic first too: `A=120; sed -n "$A,$((A+75))p" f` names A bare
        // inside `$(( ))`, which keeps the assignment pass from writing `$A`
        // until that use reads `$((120+75))`.
        let loops = resolvingLiteralForLoops(resolvingQuotesForReaders(command))
        resolved.command = resolvingArithmeticLiterals(
            resolvingLiteralAssignments(resolvingArithmeticLiterals(loops), home: home?.rawValue))
        return resolved
    }
}
