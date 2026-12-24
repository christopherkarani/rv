import Testing
import RVDomain
@testable import RVPolicy

@Suite("ReviewTimeout")
struct ReviewTimeoutTests {
    @Test func expiresSlowOperation() async {
        await #expect(throws: ActionReviewerError.timeout) {
            try await ReviewTimeout.run(timeout: .milliseconds(20)) {
                try await Task.sleep(for: .seconds(5))
                return 1
            }
        }
    }

    @Test func returnsFastOperation() async throws {
        let value = try await ReviewTimeout.run(timeout: .seconds(1)) {
            7
        }
        #expect(value == 7)
    }
}
