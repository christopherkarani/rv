/// Supervisor-side injection resolved for one authorized HTTP action.
/// Host memory only: passed as an argument to the performing transport
/// (and to the legacy `credentialDelivery` tap when one is set), never
/// encoded, never logged, never sent over the pipes. Public so
/// supervisor-side transports in other modules can consume it; the cage
/// is a separate process and cannot reach host-side Swift state at all.
public struct BrokeredCredentialInjection: Sendable, Equatable, CustomStringConvertible,
    CustomDebugStringConvertible
{
    public var credentialName: String
    public var host: String
    public var value: String

    package init(credentialName: String, host: String, value: String) {
        self.credentialName = credentialName
        self.host = host
        self.value = value
    }

    /// Redacted by construction: interpolating an injection into a log
    /// line can never carry the secret value with it.
    public var description: String {
        "BrokeredCredentialInjection(credentialName: \(credentialName), host: \(host), value: <redacted>)"
    }

    public var debugDescription: String { description }
}
