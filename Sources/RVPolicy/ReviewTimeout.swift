import RVDomain

/// Caps a model call so an unavailable or hung host cannot stall the live path.
enum ReviewTimeout: Sendable {
    static func run<T: Sendable>(
        timeout: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ActionReviewerError.timeout
            }
            do {
                guard let value = try await group.next() else {
                    throw ActionReviewerError.unsupported
                }
                group.cancelAll()
                return value
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }
}
