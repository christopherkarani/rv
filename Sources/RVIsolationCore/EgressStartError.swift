/// Why a loopback listener (the egress proxy or the secret gateway) could
/// not bind. Carries the phase plus the errno (or EAI code) observed there.
/// Callers fail closed; the value exists for diagnostics and tests.
public enum EgressStartError: Error, Sendable, Equatable {
    /// `getaddrinfo("127.0.0.1", "0")` failed; the code is the EAI result.
    case resolveLoopbackFailed(code: Int32)
    case socketFailed(errno: Int32)
    case bindFailed(errno: Int32)
    case listenFailed(errno: Int32)
    case addressFailed(errno: Int32)
    /// The system had no thread to accept connections on.
    case threadFailed
}
