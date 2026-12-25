#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import RVMicroVMCore
import Synchronization

/// A download that could not finish, in the words rv says plainly.
package struct DownloadFailure: Error, CustomStringConvertible {
    package let kind: MicroVMPrepareFailure
    package let description: String

    package init(kind: MicroVMPrepareFailure, description: String) {
        self.kind = kind
        self.description = description
    }
}

/// Downloads one file over HTTPS into `partial`, picking up after the bytes
/// already there (`Range`), with retries for a dropped connection
/// (`MicroVMDownloadRetry`). The partial file stays on disk when the
/// retries run out or the person presses Ctrl-C, so the next launch goes on
/// from there. URLSession, not the registry client's HTTP/2 stream: a long
/// layer over a slow link closed that stream mid-way with nothing kept.
package struct ResumableDownload: Sendable {
    package let reporter: PrepareReporter
    let retry = MicroVMDownloadRetry.standard

    package init(reporter: PrepareReporter) { self.reporter = reporter }

    /// Fetches `url` into `partial`, whole, and returns its size.
    /// `authorize` gives the request's extra headers; it is asked again
    /// with `refresh` true after a 401 (a registry's bearer token).
    package func fetch(
        _ url: URL, into partial: URL, expectedSize: Int64?,
        authorize: @Sendable (_ refresh: Bool) async throws -> [String: String] = { _ in [:] }
    ) async throws -> Int64 {
        var attempt = 1
        var refreshed = false
        var headers = try await authorize(false)
        while true {
            let before = fileSize(partial)
            do {
                if let expectedSize, before == expectedSize { return before }
                try await RangeTransfer.run(
                    url: url, headers: headers, partial: partial, expectedSize: expectedSize, reporter: reporter)
                let size = fileSize(partial)
                // A connection that ended early without an error is a drop too.
                if let expectedSize, size < expectedSize {
                    throw DownloadFailure(kind: .network, description: "the connection ended early")
                }
                return size
            } catch let status as RangeTransfer.Status where status.code == 401 && refreshed == false {
                refreshed = true
                headers = try await authorize(true)
                continue
            } catch let status as RangeTransfer.Status where status.code == 416 {
                // The server has nothing past what is here: either it is
                // all here, or the partial is from something else.
                if let expectedSize, fileSize(partial) == expectedSize { continue }
                reporter.drop(fileSize(partial))
                try? FileManager.default.removeItem(at: partial)
                guard attempt < retry.limit else { throw DownloadFailure(kind: .network, description: "HTTP 416 for \(url.host ?? "")") }
            } catch let status as RangeTransfer.Status {
                guard status.retryable, attempt < retry.limit else {
                    throw DownloadFailure(kind: status.retryable ? .network : .other, description: "HTTP \(status.code) from \(url.host ?? "")")
                }
            } catch let failure as DownloadFailure where failure.kind != .network || attempt >= retry.limit {
                throw failure
            } catch {
                if Task.isCancelled { throw error }
                let ns = error as NSError
                if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) || ns.code == Int(EDQUOT) {
                    throw DownloadFailure(kind: .disk, description: "the disk is full")
                }
                guard isNetworkError(error), attempt < retry.limit || fileSize(partial) > before else {
                    throw DownloadFailure(kind: isNetworkError(error) ? .network : .other, description: "\(error)")
                }
            }
            // Bytes that arrived reset the count: a slow link that keeps
            // moving never gives up.
            attempt = fileSize(partial) > before ? 2 : attempt + 1
            reporter.retrying(attempt: attempt, limit: retry.limit)
            try await Task.sleep(nanoseconds: UInt64(retry.delay(beforeAttempt: attempt) * 1_000_000_000))
        }
    }

}

package func fileSize(_ url: URL) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
}

/// One GET with `Range`, appended to the partial file through a URLSession
/// data delegate (chunks, not bytes, so a fast link is not held up).
enum RangeTransfer {
    struct Status: Error {
        let code: Int
        var retryable: Bool { code == 408 || code == 429 || code >= 500 }
    }

    static func run(
        url: URL, headers: [String: String], partial: URL, expectedSize: Int64?, reporter: PrepareReporter
    ) async throws {
        try FileManager.default.createDirectory(
            at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: partial.path) == false {
            guard FileManager.default.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw DownloadFailure(kind: .disk, description: "cannot create \(partial.path)") }
        }
        let have = ((try? FileManager.default.attributesOfItem(atPath: partial.path)[.size]) as? NSNumber)?.int64Value ?? 0
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let range = microVMResumeRange(have: have) { request.setValue(range, forHTTPHeaderField: "Range") }
        // The pinned size and digest are of the file itself, and half of a
        // compressed answer cannot be unpacked.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let delegate = try Receiver(partial: partial, have: have, expectedSize: expectedSize, reporter: reporter,
                                    authorizationHost: url.host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 6 * 60 * 60
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { finish(session) }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                delegate.start(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    #if canImport(FoundationNetworking)
    private static let finished = Mutex<[URLSession]>([])

    /// Keeps the session. When the last hold on one goes, this Foundation can
    /// free the part of it that watches the connections while a callback on
    /// another thread still uses it, and the whole process aborts
    /// ("_MultiHandle deallocated with non-zero retain count", about one
    /// download in ten). There is one for each request, so a few.
    private static func finish(_ session: URLSession) {
        finished.withLock { $0.append(session) }
    }
    #else
    private static func finish(_ session: URLSession) { session.finishTasksAndInvalidate() }
    #endif

    /// The partial file while one request adds to it.
    ///
    /// Behind an HTTPS proxy, URLSession on Linux reports the proxy's own
    /// `200` for the tunnel first, then the server's answer. So an answer
    /// changes the file only when bytes follow it.
    struct Body {
        private let handle: FileHandle
        /// The newest answer.
        private var code = 0
        private var started = false

        init(_ partial: URL) throws {
            handle = try FileHandle(forWritingTo: partial)
            try handle.seekToEnd()
        }

        mutating func answered(_ code: Int) throws(Status) {
            self.code = code
            guard code == 200 || code == 206 else { throw Status(code: code) }
        }

        /// True when the server sent the whole file, not the rest of it, so
        /// what was here is gone.
        mutating func write(_ data: Data) throws -> Bool {
            let restarts = started == false && code == 200
            started = true
            if restarts { try handle.truncate(atOffset: 0) }
            try handle.write(contentsOf: data)
            return restarts
        }

        func close() {
            try? handle.synchronize()
            try? handle.close()
        }
    }

    /// Appends what arrives; resolves the continuation once, at the end.
    final class Receiver: NSObject, URLSessionDataDelegate, Sendable {
        private struct State {
            var body: Body
            var continuation: CheckedContinuation<Void, any Error>?
            var failure: (any Error)?
            /// How it ended before anyone waited for it: cancelled at once.
            var ended: Result<Void, any Error>?
        }

        private let state: Mutex<State>
        private let have: Int64
        private let expectedSize: Int64?
        private let reporter: PrepareReporter
        private let authorizationHost: String?

        init(partial: URL, have: Int64, expectedSize: Int64?, reporter: PrepareReporter, authorizationHost: String?) throws {
            state = Mutex(State(body: try Body(partial)))
            self.have = have
            self.expectedSize = expectedSize
            self.reporter = reporter
            self.authorizationHost = authorizationHost
        }

        func start(_ continuation: CheckedContinuation<Void, any Error>) {
            let ended = state.withLock { state in
                if state.ended == nil { state.continuation = continuation }
                return state.ended
            }
            if let ended { continuation.resume(with: ended) }
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let goesOn: Bool = state.withLock { state in
                do {
                    try state.body.answered(code)
                    return true
                } catch {
                    state.failure = error
                    return false
                }
            }
            completionHandler(goesOn ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let restarted: Bool? = state.withLock { state in
                guard state.failure == nil else { return nil }
                do {
                    return try state.body.write(data)
                } catch {
                    state.failure = error
                    return nil
                }
            }
            guard let restarted else { return dataTask.cancel() }
            if restarted { reporter.drop(have) }
            reporter.add(Int64(data.count))
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            // Keep the range; never carry the registry's token to another host.
            var next = request
            if let range = task.originalRequest?.value(forHTTPHeaderField: "Range") {
                next.setValue(range, forHTTPHeaderField: "Range")
            }
            if request.url?.host != authorizationHost { next.setValue(nil, forHTTPHeaderField: "Authorization") }
            completionHandler(next)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let (continuation, result) = state.withLock { state in
                state.body.close()
                let continuation = state.continuation
                state.continuation = nil
                let result: Result<Void, any Error> = (state.failure ?? error).map { .failure($0) } ?? .success(())
                if continuation == nil { state.ended = result }
                return (continuation, result)
            }
            continuation?.resume(with: result)
        }
    }
}
