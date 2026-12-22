import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import CryptoKit
import Darwin
import Foundation
import NIOCore
import RVMicroVMCore
import Synchronization

/// A download that could not finish, in the words rv says plainly.
struct DownloadFailure: Error, CustomStringConvertible {
    let kind: MicroVMPrepareFailure
    let description: String
}

/// Downloads one file over HTTPS into `partial`, picking up after the bytes
/// already there (`Range`), with retries for a dropped connection
/// (`MicroVMDownloadRetry`). The partial file stays on disk when the
/// retries run out or the person presses Ctrl-C, so the next launch goes on
/// from there. URLSession, not the registry client's HTTP/2 stream: a long
/// layer over a slow link closed that stream mid-way with nothing kept.
struct ResumableDownload: Sendable {
    let reporter: PrepareReporter
    var retry = MicroVMDownloadRetry.standard

    /// Fetches `url` into `partial`, whole, and returns its size.
    /// `authorize` gives the request's extra headers; it is asked again
    /// with `refresh` true after a 401 (a registry's bearer token).
    func fetch(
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

func fileSize(_ url: URL) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
}

func hexString(_ digest: SHA256Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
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
        let delegate = try Receiver(partial: partial, have: have, expectedSize: expectedSize, reporter: reporter,
                                    authorizationHost: url.host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 6 * 60 * 60
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                delegate.start(continuation)
                session.dataTask(with: request).resume()
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    /// Appends what arrives; resolves the continuation once, at the end.
    final class Receiver: NSObject, URLSessionDataDelegate, Sendable {
        private struct State {
            var handle: FileHandle
            var continuation: CheckedContinuation<Void, any Error>?
            var failure: (any Error)?
            var restarted = false
        }

        private let state: Mutex<State>
        private let have: Int64
        private let expectedSize: Int64?
        private let reporter: PrepareReporter
        private let authorizationHost: String?

        init(partial: URL, have: Int64, expectedSize: Int64?, reporter: PrepareReporter, authorizationHost: String?) throws {
            let handle = try FileHandle(forWritingTo: partial)
            try handle.seekToEnd()
            state = Mutex(State(handle: handle))
            self.have = have
            self.expectedSize = expectedSize
            self.reporter = reporter
            self.authorizationHost = authorizationHost
        }

        func start(_ continuation: CheckedContinuation<Void, any Error>) {
            state.withLock { $0.continuation = continuation }
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 206:
                completionHandler(.allow)
            case 200:
                // The server sent the whole file: start the partial over.
                let restarted: Bool = state.withLock { state in
                    do {
                        try state.handle.truncate(atOffset: 0)
                        state.restarted = true
                        return true
                    } catch {
                        state.failure = error
                        return false
                    }
                }
                if restarted { reporter.drop(have) }
                completionHandler(restarted ? .allow : .cancel)
            default:
                state.withLock { $0.failure = Status(code: code) }
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let wrote: Bool = state.withLock { state in
                guard state.failure == nil else { return false }
                do {
                    try state.handle.write(contentsOf: data)
                    return true
                } catch {
                    state.failure = error
                    return false
                }
            }
            if wrote { reporter.add(Int64(data.count)) } else { dataTask.cancel() }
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
            let (continuation, result): (CheckedContinuation<Void, any Error>?, (any Error)?) = state.withLock { state in
                try? state.handle.synchronize()
                try? state.handle.close()
                let continuation = state.continuation
                state.continuation = nil
                return (continuation, state.failure ?? error)
            }
            if let result { continuation?.resume(throwing: result) } else { continuation?.resume() }
        }
    }
}

/// The registry client for `prepare`: manifests and small blobs through
/// Containerization's client, retried on a dropped connection; layers
/// through `ResumableDownload`, kept in `<root>/downloads` until whole.
struct ResumingRegistryClient: ContentClient {
    let inner: RegistryClient
    let registryHost: String
    let downloads: URL
    let reporter: PrepareReporter
    let token = BearerToken()

    func fetch<T: Codable>(name: String, descriptor: Descriptor) async throws -> T {
        try await retrying { try await inner.fetch(name: name, descriptor: descriptor) }
    }

    func fetchData(name: String, descriptor: Descriptor) async throws -> Data {
        let data = try await retrying { try await inner.fetchData(name: name, descriptor: descriptor) }
        reporter.add(Int64(data.count))
        return data
    }

    func fetchBlob(name: String, descriptor: Descriptor, into file: URL, progress: ProgressHandler?) async throws -> (Int64, SHA256Digest) {
        guard let hex = MicroVMDigest.hex(descriptor.digest),
            let url = URL(string: "https://\(registryHost)/v2/\(name)/blobs/\(descriptor.digest)")
        else { throw DownloadFailure(kind: .other, description: "unsupported digest \(descriptor.digest)") }
        let partial = downloads.appendingPathComponent("\(hex).partial")
        let download = ResumableDownload(reporter: reporter)
        let host = registryHost
        let mediaType = descriptor.mediaType
        let token = self.token
        let size = try await download.fetch(url, into: partial, expectedSize: descriptor.size) { refresh in
            var headers = ["Accept": mediaType]
            if let bearer = try await token.value(host: host, name: name, refresh: refresh) {
                headers["Authorization"] = "Bearer \(bearer)"
            }
            return headers
        }
        let digest = try sha256Digest(of: partial)
        guard hexString(digest) == hex, size == descriptor.size else {
            try? FileManager.default.removeItem(at: partial)
            throw DownloadFailure(kind: .verify, description: "\(descriptor.digest) did not match what arrived")
        }
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: partial, to: file)
        if mediaType.contains("layer") { reporter.layerDone() }
        return (size, digest)
    }

    func push<T: Sendable & AsyncSequence>(
        name: String, ref: String, descriptor: Descriptor, streamGenerator: () throws -> T, progress: ProgressHandler?
    ) async throws where T.Element == ByteBuffer {
        throw DownloadFailure(kind: .other, description: "push is not supported")
    }

    /// Small requests, tried again when the connection drops.
    func retrying<T>(_ work: () async throws -> T) async throws -> T {
        try await retryingNetwork(reporter: reporter, work)
    }
}

/// An anonymous pull token from the registry's own token service, asked
/// for once (again after a 401).
final class BearerToken: Sendable {
    private let cached = Mutex<String?>(nil)

    func value(host: String, name: String, refresh: Bool) async throws -> String? {
        if refresh == false, let token = cached.withLock({ $0 }) { return token }
        guard let probe = URL(string: "https://\(host)/v2/") else { return nil }
        var request = URLRequest(url: probe, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "GET"
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 401,
            let header = http.value(forHTTPHeaderField: "WWW-Authenticate"),
            let challenge = MicroVMBearerChallenge(header: header),
            var components = URLComponents(string: challenge.realm)
        else { return nil }
        var items = components.queryItems ?? []
        if let service = challenge.service { items.append(URLQueryItem(name: "service", value: service)) }
        items.append(URLQueryItem(name: "scope", value: "repository:\(name):pull"))
        components.queryItems = items
        guard let tokenURL = components.url else { return nil }
        let (data, tokenResponse) = try await URLSession.shared.data(
            for: URLRequest(url: tokenURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
        guard (tokenResponse as? HTTPURLResponse)?.statusCode == 200,
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let token = (object["token"] as? String) ?? (object["access_token"] as? String)
        else { throw DownloadFailure(kind: .network, description: "\(host) gave no pull token") }
        cached.withLock { $0 = token }
        return token
    }
}

func sha256Digest(of file: URL) throws -> SHA256Digest {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    return hasher.finalize()
}
