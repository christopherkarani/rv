import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import CryptoKit
import Darwin
import Foundation
import NIOCore
import RVBoxHost
import RVMicroVMCore
import Synchronization

func hexString(_ digest: SHA256Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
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
