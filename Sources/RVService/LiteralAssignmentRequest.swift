import RVDomain
import RVEngine

extension EvaluationRequest {
    /// The request rv judges: its command with the variables the same
    /// command set to a literal written in place
    /// (`resolvingLiteralAssignments`), each loop over literal words written out
    /// once per word (`resolvingLiteralForLoops`), and a name set to a number written
    /// in place in its arithmetic (`resolvingArithmeticLiterals`). The request as sent stays the one
    /// grants, the ledger and the copy-first step see.
    func literalsResolved(_ home: HomePath?) -> EvaluationRequest {
        var resolved = self
        resolved.command = resolvingArithmeticLiterals(
            resolvingLiteralAssignments(resolvingLiteralForLoops(command), home: home?.rawValue))
        return resolved
    }
}
