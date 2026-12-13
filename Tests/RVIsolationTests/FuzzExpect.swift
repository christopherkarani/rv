import RVTestLaws
import Testing

// The mutator, budget and generator live in Tests/RVTestLaws/Fuzz.swift.
// Only this assertion stays per target: it needs `import Testing`.

extension FuzzBudget {
    /// Expects `found` to be empty. A failure names the first few in its
    /// message and attaches the whole list, which CI keeps (`swift test
    /// --attachments-path`), so every failing input survives without a rerun.
    func expectNone(
        _ found: [String],
        _ what: String,
        shown: Int = 3,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(found.isEmpty, "\(failure(found, what, shown: shown) ?? "")", sourceLocation: sourceLocation)
        guard found.isEmpty == false else { return }
        let file = attachment(found, testID: Test.current.map { "\($0.id)" })
        Attachment.record(file.body, named: file.name, sourceLocation: sourceLocation)
    }
}
