import Testing
@testable import RVService

/// Gives rv's copy before a command more than its 1.5 s, for suites that
/// check what is kept and not how fast: on a loaded machine the copy runs
/// out of time, and then the command stops.
struct CopyBudgetTrait: SuiteTrait, TestTrait, TestScoping {
    let budget: Duration
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        try await UndoHookPoint.$budget.withValue(budget) { try await function() }
    }
}

extension Trait where Self == CopyBudgetTrait {
    static func copyBudget(_ budget: Duration) -> Self { Self(budget: budget) }
}
