#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A resolved secret. Never prints its contents.
public struct SecretValue: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let maximumBytes = 16 * 1024

    let bytes: [UInt8]

    public init?(_ bytes: [UInt8]) {
        guard bytes.isEmpty == false, bytes.count <= Self.maximumBytes, bytes.contains(0) == false else {
            return nil
        }
        self.bytes = bytes
    }

    public init?(_ text: String) {
        self.init(Array(text.utf8))
    }

    var text: String? {
        String(bytes: bytes, encoding: .utf8)
    }

    /// The raw value, only for a trusted child process's environment or a scrubber.
    public func revealed() -> [UInt8] { bytes }

    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
    /// `dump` and a failed `#expect` render a value from its `Mirror`, not its description.
    public var customMirror: Mirror { Mirror(self, children: []) }
}

public enum SecretResolutionError: Error, Sendable, Equatable, CustomStringConvertible {
    /// `"\(error)"` prints `message`, never the case name.
    public var description: String { message }

    case notFound(String)
    case providerUnavailable(String)
    case failed(String)
    case timedOut(String)
    case invalidValue(String)

    public var message: String {
        switch self {
        case .notFound(let detail): "not found: \(detail)"
        case .providerUnavailable(let detail): "provider unavailable: \(detail)"
        case .failed(let detail): "provider failed: \(detail)"
        case .timedOut(let detail): "timed out: \(detail)"
        case .invalidValue(let detail): "unusable value: \(detail)"
        }
    }
}

/// Host-side reads. Tests inject fakes; production uses `.live`.
public struct SecretResolver: Sendable {
    /// Internal: callers outside RVIsolation read values only through
    /// `SecretRelease`, which admits them against organization policy first.
    var resolve: @Sendable (SecretSource) -> Result<SecretValue, SecretResolutionError>
    /// A cheap marker that changes when the source's value may have, read
    /// without the value. Nil when the source has none or cannot be read.
    public var version: @Sendable (SecretSource) -> String?
    /// Resolves the sources a provider can fetch together, keyed by their
    /// index in the input. Anything missing is resolved with `resolve`.
    var prefetch: @Sendable ([SecretSource]) -> [Int: Result<SecretValue, SecretResolutionError>]

    public init(
        resolve: @escaping @Sendable (SecretSource) -> Result<SecretValue, SecretResolutionError>,
        version: @escaping @Sendable (SecretSource) -> String? = { _ in nil },
        prefetch: @escaping @Sendable ([SecretSource]) -> [Int: Result<SecretValue, SecretResolutionError>] = { _ in [:] }
    ) {
        self.resolve = resolve
        self.version = version
        self.prefetch = prefetch
    }

    public static func live(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String
    ) -> SecretResolver {
        SecretResolver(resolve: { source in
            switch source {
            case .keychain(let service, let account):
                guard let data = KeychainReader.live.read(service, account) else {
                    return .failure(.notFound(
                        "keychain item \(DisplayedText.field(service)) / \(DisplayedText.field(account))"))
                }
                return value(Array(data), from: "keychain item \(service) / \(account)")
            case .hostEnvironment(let variable):
                guard let text = environment[variable] else {
                    return .failure(.notFound("host variable \(variable) is not set"))
                }
                return value(Array(text.utf8), from: "host variable \(variable)")
            case .onePassword(let reference):
                return SecretCommandProviders.onePassword(reference, environment: environment)
            case .vault(let path, let field, let address):
                return SecretVaultProvider.read(
                    path: path, field: field, address: address, environment: environment, home: home)
            case .awsSecretsManager(let secretID, let field, let region):
                return SecretCommandProviders.aws(
                    secretID: secretID, field: field, region: region, environment: environment)
            case .infisical(let name, let project, let environmentName, let path):
                return SecretCommandProviders.infisical(
                    name: name, project: project, environmentName: environmentName, path: path, environment: environment)
            case .bitwarden(let id):
                return SecretCommandProviders.bitwarden(id: id, environment: environment)
            case .gcp(let secret, let project, let version):
                return SecretCommandProviders.gcp(secret: secret, project: project, version: version, environment: environment)
            case .azure(let vault, let name, let version):
                return SecretCommandProviders.azure(vault: vault, name: name, version: version, environment: environment)
            case .awsProfile(let profile):
                return SecretCommandProviders.awsProfile(profile, environment: environment)
            case .oauth(let oauth):
                return OAuthTokenMinter.live(home: home).mint(oauth)
            }
        }, version: { source in
            guard case .keychain(let service, let account) = source else { return nil }
            return KeychainReader.modificationMarker(service, account)
        }, prefetch: { sources in
            // Only 1Password batches today: one `op inject` instead of one unlock per secret.
            let references = sources.enumerated().compactMap { index, source -> (Int, String)? in
                guard case .onePassword(let reference) = source else { return nil }
                return (index, reference)
            }
            guard Set(references.map(\.1)).count > 1 else { return [:] }
            let resolved = SecretCommandProviders.onePasswordBatch(references.map(\.1), environment: environment)
            var results: [Int: Result<SecretValue, SecretResolutionError>] = [:]
            for (index, reference) in references { results[index] = resolved[reference] }
            return results
        })
    }

    static func value(_ bytes: [UInt8], from origin: String) -> Result<SecretValue, SecretResolutionError> {
        var trimmed = bytes
        while let last = trimmed.last, last == 10 || last == 13 { trimmed.removeLast() }
        guard let value = SecretValue(trimmed) else {
            return .failure(.invalidValue("\(origin) is empty, larger than 16 KiB, or contains NUL"))
        }
        return .success(value)
    }
}

enum SecretCommandProviders {
    static func onePassword(
        _ reference: String,
        environment: [String: String]
    ) -> Result<SecretValue, SecretResolutionError> {
        guard let op = executable("op", environment: environment) else {
            return .failure(unavailable("1Password CLI `op`"))
        }
        guard let run = BoundedProcess.run(op, ["read", "--no-newline", reference], environment: environment) else {
            return .failure(.timedOut("1Password read of \(reference)"))
        }
        guard run.status == 0 else {
            return .failure(.failed("op read \(reference) exited \(run.status): \(run.stderrSummary)"))
        }
        return SecretResolver.value(run.stdout, from: reference)
    }

    /// Resolves several 1Password references with one `op inject`, so a
    /// launch unlocks 1Password once rather than once per secret. The
    /// template goes to `op` on stdin and the output stays in memory;
    /// neither touches disk. One bad reference fails the whole call, so a
    /// failed batch falls back to `op read` per reference, which also names
    /// the bad one.
    static func onePasswordBatch(
        _ references: [String],
        environment: [String: String]
    ) -> [String: Result<SecretValue, SecretResolutionError>] {
        let unique = Array(Set(references)).sorted()
        func individually(_ refs: [String]) -> [String: Result<SecretValue, SecretResolutionError>] {
            Dictionary(uniqueKeysWithValues: refs.map { ($0, onePassword($0, environment: environment)) })
        }
        let batchable = unique.filter(OnePasswordInject.canTemplate)
        guard batchable.count > 1, let op = executable("op", environment: environment) else {
            return individually(unique)
        }
        var results = individually(unique.filter { OnePasswordInject.canTemplate($0) == false })
        let inject = OnePasswordInject(references: batchable)
        let cap = batchable.count * (SecretValue.maximumBytes + 128) + inject.template.count
        guard let run = BoundedProcess.run(
            op, ["inject"], environment: environment, maximumOutputBytes: cap + 1, input: inject.template)
        else {
            // A timeout is usually an unanswered unlock prompt; retrying per
            // reference would only prompt again for each.
            for reference in batchable { results[reference] = .failure(.timedOut("1Password inject of \(reference)")) }
            return results
        }
        guard run.status == 0, run.stdout.count <= cap else { return results.merging(individually(batchable)) { $1 } }
        let values = inject.parse(run.stdout)
        for reference in batchable {
            results[reference] = values[reference].map { SecretResolver.value($0, from: reference) }
                ?? onePassword(reference, environment: environment)
        }
        return results
    }

    static func aws(
        secretID: String,
        field: String?,
        region: String?,
        environment: [String: String]
    ) -> Result<SecretValue, SecretResolutionError> {
        // Never a URL: the AWS CLI would load `file://…` from disk as the id.
        guard AWSSecretID.isValid(secretID) else { return .failure(.notFound("an AWS secret id that is not a secret name or ARN")) }
        guard let aws = executable("aws", environment: environment) else {
            return .failure(unavailable("AWS CLI `aws`"))
        }
        var arguments = [
            "secretsmanager", "get-secret-value", "--secret-id", secretID,
            "--query", "SecretString", "--output", "text",
        ]
        if let region { arguments += ["--region", region] }
        guard let run = BoundedProcess.run(aws, arguments, environment: environment) else {
            return .failure(.timedOut("AWS Secrets Manager read of \(secretID)"))
        }
        guard run.status == 0 else {
            return .failure(.failed("aws secretsmanager \(secretID) exited \(run.status): \(run.stderrSummary)"))
        }
        guard let field else { return SecretResolver.value(run.stdout, from: secretID) }
        guard let object = try? JSONSerialization.jsonObject(with: Data(run.stdout)) as? [String: Any],
            let picked = object[field] as? String
        else { return .failure(.notFound("field \(field) in \(secretID)")) }
        return SecretResolver.value(Array(picked.utf8), from: "\(secretID).\(field)")
    }

    /// The profile's credential set as the `credential_process` JSON the AWS
    /// CLI prints. `AWSCredentialSet` checks its shape before anything signs.
    static func awsProfile(_ profile: String, environment: [String: String]) -> Result<SecretValue, SecretResolutionError> {
        guard let aws = executable("aws", environment: environment) else {
            return .failure(unavailable("AWS CLI `aws`"))
        }
        return command(
            aws, ["configure", "export-credentials", "--profile", profile, "--format", "process"],
            environment: environment, label: "aws profile \(profile)"
        ) { $0 }
    }

    static func infisical(
        name: String, project: String?, environmentName: String?, path: String?, environment: [String: String]
    ) -> Result<SecretValue, SecretResolutionError> {
        guard let binary = executable("infisical", environment: environment) else {
            return .failure(unavailable("Infisical CLI `infisical`"))
        }
        var arguments = ["secrets", "get", name, "--plain", "--silent"]
        if let project { arguments += ["--projectId", project] }
        if let environmentName { arguments += ["--env", environmentName] }
        if let path { arguments += ["--path", path] }
        return command(binary, arguments, environment: environment, label: "infisical \(name)") { $0 }
    }

    static func bitwarden(id: String, environment: [String: String]) -> Result<SecretValue, SecretResolutionError> {
        guard let binary = executable("bws", environment: environment) else {
            return .failure(unavailable("Bitwarden Secrets Manager CLI `bws`"))
        }
        return command(binary, ["secret", "get", id], environment: environment, label: "bws \(id)") { stdout in
            guard let object = try? JSONSerialization.jsonObject(with: Data(stdout)) as? [String: Any],
                let value = object["value"] as? String
            else { return nil }
            return Array(value.utf8)
        }
    }

    static func gcp(
        secret: String, project: String?, version: String, environment: [String: String]
    ) -> Result<SecretValue, SecretResolutionError> {
        guard let binary = executable("gcloud", environment: environment) else {
            return .failure(unavailable("Google Cloud CLI `gcloud`"))
        }
        var arguments = ["secrets", "versions", "access", version, "--secret", secret]
        if let project { arguments += ["--project", project] }
        return command(binary, arguments, environment: environment, label: "gcloud \(secret)") { $0 }
    }

    static func azure(
        vault: String, name: String, version: String?, environment: [String: String]
    ) -> Result<SecretValue, SecretResolutionError> {
        guard let binary = executable("az", environment: environment) else {
            return .failure(unavailable("Azure CLI `az`"))
        }
        var arguments = [
            "keyvault", "secret", "show", "--vault-name", vault, "--name", name, "--query", "value", "-o", "tsv",
        ]
        if let version { arguments += ["--version", version] }
        return command(binary, arguments, environment: environment, label: "az \(vault)/\(name)") { $0 }
    }

    /// Runs a provider CLI. `extract` returns the secret bytes, or nil when the
    /// output is the wrong shape. The raw output is never put in an error.
    static func command(
        _ executable: String, _ arguments: [String], environment: [String: String], label: String,
        extract: ([UInt8]) -> [UInt8]?
    ) -> Result<SecretValue, SecretResolutionError> {
        guard let run = BoundedProcess.run(executable, arguments, environment: environment) else {
            return .failure(.timedOut("\(label) did not finish within 30 seconds"))
        }
        guard run.status == 0 else {
            return .failure(.failed("\(label) exited \(run.status)"))
        }
        guard run.stdout.count < 1_048_576 else {
            return .failure(.invalidValue("\(label) returned 1 MiB or more"))
        }
        guard let bytes = extract(run.stdout) else {
            return .failure(.failed("\(label) did not return a usable value"))
        }
        return SecretResolver.value(bytes, from: label)
    }

    /// Searched first, in order. Fixed, so the caller's environment (which
    /// an agent can shape) cannot choose the binary that receives a secret.
    /// Tests bind other directories.
    @TaskLocal static var trustedDirectories = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]

    /// The absolute path to run for `name`: the first match in
    /// `trustedDirectories`, else in a PATH directory that only root can
    /// change. PATH comes from whoever started this process, so relative,
    /// user-owned, and group- or world-writable entries are skipped, and so
    /// is a binary that resolves outside such directories.
    static func executable(_ name: String, environment: [String: String]) -> String? {
        for directory in trustedDirectories {
            let candidate = (directory as NSString).appendingPathComponent(name)
            if access(candidate, X_OK) == 0 { return candidate }
        }
        for entry in (environment["PATH"] ?? "").split(separator: ":").map(String.init) where entry.hasPrefix("/") {
            guard let directory = realPath(entry), rootLocked(directory, leaf: S_IFDIR) else { continue }
            let candidate = (directory as NSString).appendingPathComponent(name)
            guard access(candidate, X_OK) == 0, let target = realPath(candidate), rootLocked(target, leaf: S_IFREG)
            else { continue }
            return candidate
        }
        return nil
    }

    /// Why the CLI `label` names could not be run, and where rv looked.
    static func unavailable(_ label: String) -> SecretResolutionError {
        .providerUnavailable(
            "\(label) is not installed in \(trustedDirectories.joined(separator: ", ")) "
                + "or a root-owned directory on PATH that only root can write")
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// `path` (already resolved) has file type `leaf`, and it and every
    /// ancestor are owned by root and not writable by group or others.
    private static func rootLocked(_ path: String, leaf: mode_t) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == leaf else { return false }
        var current = path
        while true {
            guard stat(current, &info) == 0, info.st_uid == 0, (info.st_mode & 0o022) == 0 else {
                return false
            }
            if current == "/" { return true }
            current = (current as NSString).deletingLastPathComponent
            if current.isEmpty { return false }
        }
    }
}

/// One `op inject` template: `RV_1P_<n>={{ <reference> }}<separator>` per
/// reference. The separator is random and printable because values can hold
/// newlines and `op inject` strips control characters.
struct OnePasswordInject {
    let references: [String]
    let separator: String
    let template: [UInt8]

    init(references: [String], separator: String = "__RV_1P_SEP_\(UUID().uuidString)__") {
        self.references = references
        self.separator = separator
        template = Array(references.enumerated().map { "RV_1P_\($0.offset)={{ \($0.element) }}\(separator)" }.joined().utf8)
    }

    /// References that cannot break out of their `{{ }}` slot.
    static func canTemplate(_ reference: String) -> Bool {
        reference.contains("{") == false && reference.contains("}") == false
            && reference.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
    }

    /// Reference to raw value bytes. Text outside a known key is ignored.
    func parse(_ output: [UInt8]) -> [String: [UInt8]] {
        let marker = Array(separator.utf8)
        var values: [String: [UInt8]] = [:]
        var start = 0
        for end in SecretLeakScanner.occurrences(of: marker, in: output) + [output.count] {
            let segment = output[start..<end]
            start = end + marker.count
            guard let equals = segment.firstIndex(of: UInt8(ascii: "=")) else { continue }
            let key = String(decoding: segment[segment.startIndex..<equals], as: UTF8.self)
            guard key.hasPrefix("RV_1P_"), let index = Int(key.dropFirst(6)), references.indices.contains(index) else {
                continue
            }
            values[references[index]] = Array(segment[(equals + 1)...])
        }
        return values
    }
}

enum SecretVaultProvider {
    static func read(
        path: String,
        field: String,
        address: URL?,
        environment: [String: String],
        home: String,
        timeout: TimeInterval = 15
    ) -> Result<SecretValue, SecretResolutionError> {
        guard let base = address ?? environment["VAULT_ADDR"].flatMap(vaultAddress) else {
            return .failure(.providerUnavailable("VAULT_ADDR is not set to an https (or loopback http) URL"))
        }
        // The ambient token was issued by VAULT_ADDR's server. A definition's
        // own address (which a Varlock schema can supply) must not carry it
        // to another server, nor anywhere when VAULT_ADDR is unset: then
        // nothing says which server `~/.vault-token` belongs to.
        if let address,
            environment["VAULT_ADDR"].flatMap(vaultAddress).map({ sameOrigin($0, address) }) != true
        {
            return .failure(.providerUnavailable(
                "Vault address \(address.host ?? "") is not VAULT_ADDR; set VAULT_ADDR to it to send your Vault token there"))
        }
        let token = environment["VAULT_TOKEN"]
            ?? (try? String(contentsOfFile: (home as NSString).appendingPathComponent(".vault-token"), encoding: .utf8))
        guard let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), token.isEmpty == false else {
            return .failure(.providerUnavailable("no Vault token in VAULT_TOKEN or ~/.vault-token"))
        }
        guard let url = URL(string: base.absoluteString + "/v1/" + path) else {
            return .failure(.failed("Vault URL for \(path)"))
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(token, forHTTPHeaderField: "X-Vault-Token")
        if let namespace = environment["VAULT_NAMESPACE"], namespace.isEmpty == false {
            request.setValue(namespace, forHTTPHeaderField: "X-Vault-Namespace")
        }
        guard let (status, body) = BlockingHTTP.send(request, timeout: timeout + 1) else {
            return .failure(.timedOut("Vault read of \(path)"))
        }
        if status == 404 { return .failure(.notFound("Vault path \(path)")) }
        guard status == 200 else { return .failure(.failed("Vault returned HTTP \(status) for \(path)")) }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let data = object["data"] as? [String: Any]
        else { return .failure(.failed("Vault response for \(path) is not JSON")) }
        let fields = (data["data"] as? [String: Any]) ?? data
        guard let picked = fields[field] as? String else {
            return .failure(.notFound("field \(field) at Vault path \(path)"))
        }
        return SecretResolver.value(Array(picked.utf8), from: "\(path)#\(field)")
    }

    /// Scheme, host (case-insensitive), and port, with default ports filled in.
    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func origin(_ url: URL) -> (String, String, Int)? {
            guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
            let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1)
            return (scheme, host, port)
        }
        guard let left = origin(a), let right = origin(b) else { return false }
        return left == right
    }

    static func vaultAddress(_ text: String) -> URL? {
        if let https = SecretsDecoding.httpsOrigin(text) { return https }
        guard let components = URLComponents(string: text), components.scheme == "http",
            let host = components.host, ["127.0.0.1", "localhost", "::1"].contains(host),
            components.path.isEmpty || components.path == "/"
        else { return nil }
        var normalized = components
        normalized.path = ""
        return normalized.url
    }
}

/// Synchronous HTTPS for host-side provider reads. No cookies, cache, or redirects.
enum BlockingHTTP {
    static func send(_ request: URLRequest, timeout: TimeInterval) -> (Int, Data)? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        let delegate = NoRedirects()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let done = DispatchSemaphore(value: 0)
        let box = ResultBox()
        session.dataTask(with: request) { data, response, _ in
            if let http = response as? HTTPURLResponse {
                box.set((http.statusCode, data ?? Data()))
            }
            done.signal()
        }.resume()
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        return box.value
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: (Int, Data)?
        func set(_ value: (Int, Data)) { lock.lock(); stored = value; lock.unlock() }
        var value: (Int, Data)? { lock.lock(); defer { lock.unlock() }; return stored }
    }
}

/// Runs a provider CLI with a deadline and bounded output.
package enum BoundedProcess {
    package struct Outcome {
        package var status: Int32
        package var stdout: [UInt8]
        package var stderr: [UInt8]

        package var stderrSummary: String {
            let text = String(decoding: stderr.prefix(200), as: UTF8.self)
            let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            return DisplayedText.field(line)
        }
    }

    package static func run(
        _ executable: String,
        _ arguments: [String],
        environment: [String: String],
        timeout: TimeInterval = 30,
        maximumOutputBytes: Int = 1_048_576,
        input: [UInt8]? = nil,
        workingDirectory: String? = nil
    ) -> Outcome? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        // Left alone, the child starts where rv is, and does not start at
        // all where this user may not enter that directory.
        if let workingDirectory { process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory) }
        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let stdout = Collector(limit: maximumOutputBytes)
        let stderr = Collector(limit: 1_048_576)
        // terminationHandler, not a GCD block: the global pool can starve
        // for longer than the deadline under full-suite parallel load, and
        // a finished child then looks like a timeout.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }
        if let stdin, let input {
            // Fed through a pipe, never a file. A detached writer keeps a
            // child that does not read stdin from deadlocking the wait, and
            // blocking SIGPIPE on that thread only turns an early child exit
            // into EPIPE instead of killing rv.
            let writer = stdin.fileHandleForWriting
            #if canImport(Darwin)
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            #endif
            Thread.detachNewThread {
                var blocked = sigset_t()
                sigemptyset(&blocked)
                sigaddset(&blocked, SIGPIPE)
                pthread_sigmask(SIG_BLOCK, &blocked, nil)
                try? writer.write(contentsOf: Data(input))
                try? writer.close()
            }
        }
        // Drain both pipes on dedicated threads while waiting: polling
        // isRunning plus a post-exit readDataToEndOfFile never observes the
        // exit under swift-corelibs, so a finished child looked like a
        // 30-second timeout on Linux.
        let drained = DispatchGroup()
        for (handle, collector) in [(out.fileHandleForReading, stdout), (err.fileHandleForReading, stderr)] {
            drained.enter()
            Thread.detachNewThread {
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    collector.append(chunk)
                }
                drained.leave()
            }
        }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            if exited.wait(timeout: .now() + 2) != .success {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
            // Bounded: a grandchild can hold the pipes open past the kill.
            _ = drained.wait(timeout: .now() + 2)
            return nil
        }
        // Bounded for the same reason: exit does not mean the pipes EOF.
        _ = drained.wait(timeout: .now() + 2)
        return Outcome(status: process.terminationStatus, stdout: stdout.bytes, stderr: stderr.bytes)
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var data: [UInt8] = []
        init(limit: Int) { self.limit = limit }
        func append(_ chunk: Data) {
            lock.lock()
            if data.count < limit { data.append(contentsOf: chunk.prefix(limit - data.count)) }
            lock.unlock()
        }
        var bytes: [UInt8] { lock.lock(); defer { lock.unlock() }; return data }
    }
}
