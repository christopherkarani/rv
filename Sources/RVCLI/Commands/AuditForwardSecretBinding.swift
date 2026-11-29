import Foundation
import RVFileStore

/// Header secrets that may go to one origin only. `rv connect` records the
/// console's ingest URL in `audit-forward/console.json`; the console token
/// it stored (`RV_CONSOLE_TOKEN`) then resolves only into a forward to that
/// origin. A forward to any other `--to` (an agent's own collector) gets a
/// refusal before rv reads the token.
struct HeaderSecretBinding: Equatable, Sendable {
    /// Where a bound secret may go.
    enum Allowed: Equatable, Sendable {
        /// Only to this origin (`origin(_:)`).
        case origin(String)
        /// Nowhere: no console is recorded, so rv cannot tell where the
        /// console token belongs. Fails closed.
        case nowhere
    }

    var secrets: [String: Allowed]

    /// No secret is bound: every secret resolves as secrets.json allows.
    static let unbound = HeaderSecretBinding(secrets: [:])

    /// The console token, bound to `ingest`'s origin: what `rv connect`'s
    /// first send uses, without reading back the file it just wrote.
    static func console(ingest: URL) -> HeaderSecretBinding {
        HeaderSecretBinding(secrets: [ConnectRun.tokenSecret: Self.origin(ingest).map(Allowed.origin) ?? .nowhere])
    }

    /// The console token bound to the ingest `rv connect` recorded in
    /// `configDirectory`. The token is always `ConnectRun.tokenSecret`, never
    /// a name read from the file. A missing, unsafe, unreadable or
    /// undecodable console.json binds it to nowhere.
    static func recorded(configDirectory: URL) -> HeaderSecretBinding {
        guard case .success(let data?) = OwnerOnlyFile.read(ConsoleConnection.url(configDirectory), maximumBytes: 64 * 1024),
            let connection = try? AuditForwardStatus.decoder.decode(ConsoleConnection.self, from: data),
            let ingest = URL(string: connection.ingest)
        else { return HeaderSecretBinding(secrets: [ConnectRun.tokenSecret: .nowhere]) }
        return console(ingest: ingest)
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

    /// The first secret in `names` (sorted) that may not go to
    /// `destination`, with where it may go.
    func violation(names: Set<String>, destination: URL?) -> (secret: String, allowed: Allowed)? {
        let target = destination.flatMap(Self.origin)
        for name in names.sorted() {
            guard let allowed = secrets[name] else { continue }
            if case .origin(let origin) = allowed, origin == target { continue }
            return (name, allowed)
        }
        return nil
    }
}
