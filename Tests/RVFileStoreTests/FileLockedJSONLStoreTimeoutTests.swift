import Foundation
import RVFileStore
import Synchronization
import Testing

private struct Row: Codable, Sendable, Equatable {
    var name: String
}

private struct BodyFailure: Error {}

/// `withLock(timeout:)`: a lock another holder keeps costs at most the
/// timeout, then `lockFailed`; a free lock runs the body once.
struct FileLockedJSONLStoreTimeoutTests {
    private func store() throws -> FileLockedJSONLStore<Row> {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-timed-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return FileLockedJSONLStore<Row>(
            fileURL: root.appendingPathComponent("rows.jsonl"),
            lockURL: root.appendingPathComponent("rows.lock"),
            directoryURL: root)
    }

    @Test func aHeldLockFailsAfterTheTimeoutWithoutRunningTheBody() throws {
        let store = try store()
        let ran = Atomic<Int>(0)
        let started = ContinuousClock.now
        // Another open of the lock file holds it, as another process would.
        _ = try ExclusiveFileLock.withLock(at: store.lockURL) {
            #expect(throws: FileLockedJSONLStoreError.lockFailed) {
                try store.withLock(timeout: .milliseconds(60)) { ran.add(1, ordering: .relaxed) }
            }
        }
        let waited = ContinuousClock.now - started
        #expect(waited >= .milliseconds(60))
        #expect(waited < .seconds(5))
        #expect(ran.load(ordering: .relaxed) == 0)
    }

    @Test func aFreeLockRunsTheBodyOnce() throws {
        let store = try store()
        let ran = Atomic<Int>(0)
        try store.withLock(timeout: .zero) {
            ran.add(1, ordering: .relaxed)
            try store.save([Row(name: "a")])
        }
        #expect(ran.load(ordering: .relaxed) == 1)
        #expect(store.load() == [Row(name: "a")])
    }

    /// A body that throws, even `lockFailed`, is not retried.
    @Test func aBodyErrorIsRethrownAndNotRetried() throws {
        let store = try store()
        let ran = Atomic<Int>(0)
        #expect(throws: BodyFailure.self) {
            try store.withLock(timeout: .seconds(1)) {
                ran.add(1, ordering: .relaxed)
                throw BodyFailure()
            }
        }
        #expect(throws: FileLockedJSONLStoreError.lockFailed) {
            try store.withLock(timeout: .milliseconds(200)) {
                ran.add(1, ordering: .relaxed)
                throw FileLockedJSONLStoreError.lockFailed
            }
        }
        #expect(ran.load(ordering: .relaxed) == 2)
    }
}
