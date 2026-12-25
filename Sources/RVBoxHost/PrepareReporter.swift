#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore
import Synchronization

/// Tells rv how `prepare` is getting on (`MicroVMPrepareEvent`). The lines
/// go to stderr only when rv asked for them; the newest one is also kept in
/// `<root>/.prepare-progress`, so a second rv that waits on the lock shows
/// the same bytes instead of nothing. Byte counts are throttled to five
/// lines a second.
package final class PrepareReporter: Sendable {
    private struct State {
        var asset: MicroVMPrepareAsset = .image
        var done: Int64 = 0
        var total: Int64 = 0
        var lastLine: UInt64 = 0
        var layersDone = 0
        var layers = 0
    }

    private let state = Mutex(State())
    private let emits: Bool
    private let progressFile: URL

    package init(layout: MicroVMLayout, environment: [String: String] = ProcessInfo.processInfo.environment) {
        emits = environment[MicroVMPrepareEvent.environmentKey] == "1"
        progressFile = layout.root.appendingPathComponent(".prepare-progress")
    }

    /// Starts counting `asset`: `done` bytes already here of `total`.
    package func begin(_ asset: MicroVMPrepareAsset, done: Int64, total: Int64) {
        state.withLock { state in
            state.asset = asset
            state.done = done
            state.total = total
            state.lastLine = 0
        }
        send(.downloading(asset, done: done, total: total))
    }

    /// `count` more bytes arrived.
    package func add(_ count: Int64) {
        let event: MicroVMPrepareEvent? = state.withLock { state in
            state.done += count
            if state.total > 0, state.done > state.total { state.total = state.done }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now - state.lastLine >= 200_000_000 else { return nil }
            state.lastLine = now
            return .downloading(state.asset, done: state.done, total: state.total)
        }
        if let event { send(event) }
    }

    /// The image has `total` layers, `done` of them already here.
    package func layers(done: Int, total: Int) {
        state.withLock { state in
            state.layersDone = done
            state.layers = total
        }
        send(.layers(done: done, total: total))
    }

    /// One more layer arrived whole.
    package func layerDone() {
        let event: MicroVMPrepareEvent? = state.withLock { state in
            guard state.layers > 0 else { return nil }
            state.layersDone = min(state.layers, state.layersDone + 1)
            return .layers(done: state.layersDone, total: state.layers)
        }
        if let event { send(event) }
    }

    /// The size grew (a download whose size is learnt as it goes).
    package func addTotal(_ count: Int64) {
        state.withLock { $0.total += count }
    }

    /// A download is going to be tried again from where it stopped.
    package func retrying(attempt: Int, limit: Int, droppedBytes: Int64 = 0) {
        let event: MicroVMPrepareEvent = state.withLock { state in
            state.done = max(0, state.done - droppedBytes)
            return .retrying(state.asset, attempt: attempt, limit: limit, done: state.done, total: state.total)
        }
        send(event)
    }

    /// Bytes that were counted but are thrown away (a restart from zero).
    package func drop(_ count: Int64) {
        state.withLock { $0.done = max(0, $0.done - count) }
    }

    package func unpacking(_ asset: MicroVMPrepareAsset) { send(.unpacking(asset)) }
    /// Said only on this rv's own stderr: the shared line stays the other one's.
    package func waiting() { emit(MicroVMPrepareEvent.waiting.line) }
    package func ready() { send(.ready) }

    package func failed(_ why: MicroVMPrepareFailure) {
        let event: MicroVMPrepareEvent = state.withLock { .failed(why, done: $0.done, total: $0.total) }
        send(event)
    }

    /// The other rv's newest line, passed on while this one waits.
    package func relayOther() {
        guard let text = try? String(contentsOf: progressFile, encoding: .utf8),
            let event = MicroVMPrepareEvent(line: text)
        else { return }
        switch event {
        case .downloading, .retrying, .unpacking, .layers: emit(event.line)
        case .waiting, .failed, .ready: break
        }
    }

    /// Clears the shared line once this prepare is over.
    package func finish() {
        try? FileManager.default.removeItem(at: progressFile)
    }

    private func send(_ event: MicroVMPrepareEvent) {
        emit(event.line)
        // The shared copy: temp name, then rename, so a reader never sees half.
        let staged = progressFile.deletingLastPathComponent()
            .appendingPathComponent(".prepare-progress.\(getpid())")
        if (try? Data(event.line.utf8).write(to: staged)) != nil {
            if rename(staged.path, progressFile.path) != 0 { try? FileManager.default.removeItem(at: staged) }
        }
    }

    private func emit(_ line: String) {
        guard emits else { return }
        try? FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
    }
}

/// The plain reason a prepare stopped, for `MicroVMPrepareEvent.failed`.
package func prepareFailure(_ error: any Error) -> MicroVMPrepareFailure {
    if let failure = error as? DownloadFailure { return failure.kind }
    let ns = error as NSError
    if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) || ns.code == Int(EDQUOT) { return .disk }
    if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError { return .disk }
    if ns.domain == NSURLErrorDomain { return .network }
    if isNetworkError(error) { return .network }
    let text = String(describing: error).lowercased()
    if text.contains("digest mismatch") { return .verify }
    if text.contains("no space left") { return .disk }
    return .other
}

/// Whether `error` is a dropped or failed connection, which a retry may
/// get past: URLSession's errors and the NIO/AsyncHTTPClient errors the
/// registry client throws (an HTTP/2 stream closed, a reset, a timeout).
package func isNetworkError(_ error: any Error) -> Bool {
    if let failure = error as? DownloadFailure { return failure.kind == .network }
    let ns = error as NSError
    if ns.domain == NSURLErrorDomain { return ns.code != NSURLErrorCancelled }
    if ns.domain == NSPOSIXErrorDomain {
        return [ECONNRESET, ECONNREFUSED, ETIMEDOUT, ENETDOWN, ENETUNREACH, EHOSTUNREACH, EPIPE, ECONNABORTED]
            .map(Int.init).contains(ns.code)
    }
    let words = (String(reflecting: type(of: error)) + " " + String(describing: error)).lowercased()
    return ["nio", "httpclient", "streamclosed", "connection", "timed out", "timeout", "remote closed", "eof"]
        .contains { words.contains($0) }
}
