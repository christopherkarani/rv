#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import RVDomain
import Foundation

/// Normalizes one admitted action against the runtime RV launched.
///
/// Shell text and the raw HTTP URL are the untrusted fields. Workspace and
/// session identity come from `subject`. Unwrap-limited input produces no
/// proposal. HTTP names are resolved here so policy sees the address RV dials.
public func normalizeRuntimeAdmission(
    subject: RuntimeAdmissionSubject,
    action: RuntimeRequestedAction,
    resolve: (String) -> Result<[HTTPIPAddress], HTTPResolutionError> = resolveHTTPHost
) -> Result<ProposedAction, RuntimeAdmissionEvaluationError> {
    switch action {
    case .shell(let command):
        return normalizeRuntimeShell(subject: subject, command: command)
    case .http(let method, let url):
        return normalizeRuntimeHTTP(
            subject: subject,
            method: method,
            url: url,
            resolve: resolve
        )
    }
}

/// Resolves one HTTPS name to the addresses `getaddrinfo` returns.
///
/// Literal addresses do not come through here. An empty or failed lookup
/// produces no HTTP action. This call blocks. Contained launch uses
/// `resolveAdmittedHTTPHost`, which keeps the session reaper running.
public func resolveHTTPHost(_ name: String) -> Result<[HTTPIPAddress], HTTPResolutionError> {
    // unsafe: getaddrinfo is C. `addrinfo` holds raw pointers, and the result
    // list is walked through `pointee` until `ai_next` is nil. Every node is
    // read before the one `freeaddrinfo` in the defer; no pointer outlives it.
    var hints = unsafe addrinfo()
    unsafe hints.ai_flags = AI_ADDRCONFIG
    unsafe hints.ai_family = AF_UNSPEC
    #if canImport(Darwin)
    unsafe hints.ai_socktype = SOCK_STREAM
    unsafe hints.ai_protocol = IPPROTO_TCP
    #else
    unsafe hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
    unsafe hints.ai_protocol = Int32(IPPROTO_TCP)
    #endif
    var info: UnsafeMutablePointer<addrinfo>?
    let code = unsafe getaddrinfo(name, nil, &hints, &info)
    guard code == 0, let info = unsafe info else { return .failure(.failed) }
    defer { unsafe freeaddrinfo(info) }
    var addresses: [HTTPIPAddress] = []
    var cursor: UnsafeMutablePointer<addrinfo>? = unsafe info
    while let node = unsafe cursor {
        if let address = unsafe httpAddress(node.pointee.ai_addr) {
            if addresses.contains(address) == false {
                addresses.append(address)
            }
        }
        unsafe cursor = node.pointee.ai_next
    }
    guard addresses.isEmpty == false else { return .failure(.empty) }
    return .success(addresses)
}

private func httpAddress(_ pointer: UnsafePointer<sockaddr>?) -> HTTPIPAddress? {
    // unsafe: `ai_addr` is rebound to the sockaddr type its `sa_family` names,
    // as the sockets API defines, and only the address bytes are copied out.
    guard let pointer = unsafe pointer else { return nil }
    if unsafe pointer.pointee.sa_family == sa_family_t(AF_INET) {
        let bytes = unsafe pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { rebound in
            unsafe withUnsafeBytes(of: rebound.pointee.sin_addr) { unsafe Array($0) }
        }
        return HTTPIPAddress(ipv4: bytes)
    }
    if unsafe pointer.pointee.sa_family == sa_family_t(AF_INET6) {
        let bytes = unsafe pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { rebound in
            unsafe withUnsafeBytes(of: rebound.pointee.sin6_addr) { unsafe Array($0) }
        }
        return HTTPIPAddress(ipv6: bytes)
    }
    return nil
}

private func normalizeRuntimeShell(
    subject: RuntimeAdmissionSubject,
    command: ShellCommand
) -> Result<ProposedAction, RuntimeAdmissionEvaluationError> {
    guard let root = RepositoryRoot(validating: subject.policyWorkspace.rawValue) else {
        return .failure(.failed)
    }
    let analysis = analyzeSemantics(
        command,
        gitWorld: .unprobed,
        filesystemWorld: .probed(
            FilesystemAnalysisContext(
                workingDirectory: subject.policyWorkspace,
                repositoryRoot: root
            )
        )
    )
    let fingerprint = ActionFingerprint.make(
        "runtime",
        [
            .field(subject.session.id.rawValue.uuidString), .field(subject.policyWorkspace.rawValue),
            .field(command.rawValue),
        ]
    )
    let scope = ActionScope(workingDirectory: subject.policyWorkspace)
    switch analysis.innermost {
    case .unwrapLimited:
        return .failure(.failed)
    case .git(let git):
        return .success(
            .shell(
                ShellAction.analyzed(
                    AnalyzedShell(
                        fingerprint: fingerprint,
                        scope: scope,
                        supportingCommand: command,
                        analysis: .git(git)
                    )
                )
            )
        )
    case .filesystem(let filesystem):
        return .success(
            .shell(
                ShellAction.analyzed(
                    AnalyzedShell(
                        fingerprint: fingerprint,
                        scope: scope,
                        supportingCommand: command,
                        analysis: .filesystem(filesystem)
                    )
                )
            )
        )
    case .wrapper, .unknown:
        return .success(
            .shell(
                ShellAction.effectOnly(
                    EffectShell(
                        fingerprint: fingerprint,
                        effects: ActionEffects(),
                        resources: ActionResources(),
                        scope: scope,
                        supportingCommand: command
                    )
                )
            )
        )
    }
}
