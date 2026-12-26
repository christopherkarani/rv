import Foundation
import RVDomain

/// The proxy this machine gets out through, when rv was started with one.
///
/// Some cloud platforms and companies let a machine out only through a proxy
/// of theirs, and some add keys to its requests there. rv's own proxy then
/// dials nothing by itself: it asks that one for each connection it has
/// admitted, by name. Read as libcurl reads the environment (`HTTP_PROXY` in
/// capitals counts too, as rv is no CGI program), so this proxy
/// and the secrets gateway (URLSession) leave by the same door.
package struct EgressOuterProxy: Sendable, Equatable {
    struct Server: Sendable, Equatable {
        var host: String
        var port: Int
        /// `Proxy-Authorization`'s value, for a login in the proxy's URL.
        var login: String?
    }

    /// Asked with CONNECT, for TLS and any other tunnel.
    let tunnels: Server?
    /// Given a plain-HTTP request as it stands.
    let plain: Server?
    /// `NO_PROXY`: hosts rv still dials itself; `*` is every host.
    let exceptions: [String]

    /// The one rv was started with. Linux only: on a Mac the system's own
    /// proxy settings are what counts, and rv's proxy never read them.
    package static var live: EgressOuterProxy? {
        #if os(Linux)
        return EgressOuterProxy(environment: ProcessInfo.processInfo.environment)
        #else
        return nil
        #endif
    }

    /// Nil when the environment names no proxy rv can ask: only `http://`
    /// ones are, since a SOCKS proxy speaks another protocol and an
    /// `https://` one wants TLS before CONNECT.
    package init?(environment: [String: String]) {
        func server(_ names: [String]) -> Server? {
            names.lazy.compactMap { environment[$0] }.first { $0.isEmpty == false }.flatMap(Self.server)
        }
        tunnels = server(["https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"])
        plain = server(["http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY"])
        guard tunnels != nil || plain != nil else { return nil }
        let list = environment["no_proxy"] ?? environment["NO_PROXY"] ?? ""
        exceptions = list.lowercased().split { $0 == "," || $0.isWhitespace }.map { entry in
            String(entry.drop { $0 == "." })
        }
    }

    /// `http://[user[:password]@]host[:port]`, the scheme optional.
    static func server(_ text: String) -> Server? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard let parts = URLComponents(string: text.contains("://") ? text : "http://" + text),
            parts.scheme?.lowercased() == "http", var host = parts.host, host.isEmpty == false
        else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        let port = parts.port ?? 1080 // libcurl's own default for a proxy
        guard (1...65_535).contains(port) else { return nil }
        let login = parts.user.map { user in
            "Basic " + Data("\(user):\(parts.password ?? "")".utf8).base64EncodedString()
        }
        return Server(host: host, port: port, login: login)
    }

    /// Who carries a connection to `name`; nil when rv dials it itself.
    func server(for name: String, plain request: Bool) -> Server? {
        let excepted = exceptions.contains { $0 == "*" || $0 == name || name.hasSuffix("." + $0) }
        return excepted ? nil : request ? plain : tunnels
    }

    /// Whether `name` is one that rv never looks up for a checked request
    /// either: a name of this machine or its network, a cloud's metadata
    /// host, a name without a dot, or one that can be read as an address.
    /// The outer proxy would look it up on its own network, where such a
    /// name may lead to credentials.
    static func isPrivateName(_ name: String) -> Bool {
        switch canonicalizeHTTP(method: HTTPMethod.get.rawValue, url: "https://\(name)/") {
        case .success(let request): request.nameBlocked
        case .failure: true
        }
    }
}
