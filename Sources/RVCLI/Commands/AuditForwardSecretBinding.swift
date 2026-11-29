import Foundation

/// Header secrets that may go to one origin only. `rv connect` records the
/// console's ingest URL in `audit-forward/console.json`; the console token
/// it stored (`RV_CONSOLE_TOKEN`) then resolves only into a forward to that
/// origin. A forward to any other `--to` (an agent's own collector) gets a
/// refusal before rv reads the token.
struct HeaderSecretBinding: Equatable, Sendable {
    /// Secret name to the only origin it may be sent to.
    var origins: [String: String]

    /// No secret is bound: every secret resolves as secrets.json allows.
    static let unbound = HeaderSecretBinding(origins: [:])

    /// The binding `rv connect` recorded in `configDirectory`, if any.
    static func recorded(configDirectory: URL) -> HeaderSecretBinding {
        guard let connection = ConsoleConnection.load(configDirectory) else {
            return .unbound
        }
        // An ingest that no longer parses binds the token to nothing it can reach.
        let origin = URL(string: connection.ingest).flatMap(Self.origin) ?? "invalid:"
        return HeaderSecretBinding(origins: [connection.tokenSecret: origin])
    }

    /// `scheme://host[:port]`, lowercased, with the scheme's default port left out.
    static func origin(_ url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(), let host = components.host?.lowercased(), host.isEmpty == false
        else { return nil }
        let defaultPort = ["https": 443, "http": 80][scheme]
        let port = components.port.flatMap { $0 == defaultPort ? nil : $0 }
        return port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
    }

    /// The first secret in `names` (sorted) bound to an origin other than
    /// `destination`'s, with the origin it is bound to.
    func violation(names: Set<String>, destination: URL?) -> (secret: String, origin: String)? {
        let target = destination.flatMap(Self.origin)
        for name in names.sorted() {
            if let bound = origins[name], bound != target { return (name, bound) }
        }
        return nil
    }
}
