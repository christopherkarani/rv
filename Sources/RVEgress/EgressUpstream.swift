import Foundation
import RVDomain
import RVIsolationCore
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The connection that carries one admitted request on.
struct EgressUpstream: Sendable {
    /// What the outer proxy is told about a plain-HTTP request.
    struct Asked: Sendable, Equatable {
        /// `host:port`, as rv admitted it.
        var authority: String
        var login: String?
    }

    let fd: Int32
    /// Set when `fd` is the outer proxy itself. A tunnel through it was
    /// asked for already, and what goes into it is the target's alone.
    var asked: Asked?

    /// `header` as this upstream gets it, one block through its blank line.
    /// The outer proxy may go by `Host` where rv went by the request line,
    /// so the client's is replaced (RFC 9112 section 3.2.2).
    func header(_ header: String) -> String {
        guard let asked else { return header }
        var kept: [String] = []
        var dropping = false
        for line in header.components(separatedBy: "\r\n") {
            if line.hasPrefix(" ") == false, line.hasPrefix("\t") == false {
                dropping = line.prefix { $0 != ":" }.trimmingCharacters(in: .whitespaces).lowercased() == "host"
            }
            if dropping == false { kept.append(line) }
        }
        var added = ["Host: \(asked.authority)"]
        if let login = asked.login { added.append("Proxy-Authorization: \(login)") }
        kept.insert(contentsOf: added, at: min(1, kept.count))
        return kept.joined(separator: "\r\n")
    }
}

/// How an admitted request goes on.
enum EgressCarriage: Sendable {
    /// A CONNECT whose client waits for the answer.
    case tunnel
    /// A CONNECT already answered with 200, so that the client spoke first.
    case answeredTunnel
    /// An absolute-URI request, over plain HTTP.
    case plain
}

/// Dialing for a relay: by itself, or through the proxy this machine gets
/// out through.
extension EgressProxy {
    /// Longest the look at a name's local answer may take when the outer
    /// proxy will look it up anyway. A machine that is let out only through
    /// a proxy often has no resolver that answers.
    static let glanceTimeout: DispatchTimeInterval = .seconds(2)
    /// Longest the outer proxy may take to reach the target and say so.
    static let tunnelTimeout = 30

    /// Sends what this instance admits through `proxy` from now on; nil
    /// dials by itself. Called before `start`.
    package func leaving(through proxy: EgressOuterProxy?) -> EgressProxy {
        outer.withLock { $0 = proxy }
        return self
    }

    /// Dials for a relay, denying with the precise reason on failure.
    /// Returns nil after denying; shared by the CONNECT and absolute-URI
    /// paths so the outcome mapping lives in one place.
    ///
    /// A loopback target is this machine's, and an endpoint with owner-set
    /// private networks (`allowedIPs`) is its network's: rv dials both itself.
    func dialUpstream(
        host: String, port: Int, external: Bool, allowedIPs: EgressAllowedIPs?, client: Int32,
        as carriage: EgressCarriage
    ) -> EgressUpstream? {
        let plain = carriage == .plain
        let name = EgressDenialResponse.echoableHost(host).map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
        let through = external && allowedIPs == nil
            ? name.flatMap { name in outer.withLock { $0 }?.server(for: name, plain: plain) } : nil
        let outcome: DialOutcome
        if let through, let name {
            outcome = EgressProxy.dial(
                name: name, port: port, through: through, plain: plain, glance: glance, resolve: resolve, connect: connector)
        } else {
            outcome = EgressProxy.dial(
                host: host, port: port, external: external, allowedIPs: allowedIPs, resolve: resolve, connect: connector)
        }
        let reason: EgressDenialReason
        switch outcome {
        case .connected(let fd):
            guard plain, let through, let name else { return EgressUpstream(fd: fd) }
            return EgressUpstream(fd: fd, asked: EgressUpstream.Asked(authority: "\(name):\(port)", login: through.login))
        case .dnsFailed:
            reason = .dnsFailed
        case .addressFiltered:
            reason = .addressFiltered
        case .connectFailed:
            reason = .dialFailed
        case .outerProxyRefused:
            reason = .outerProxyRefused
        }
        switch carriage {
        case .answeredTunnel:
            endTunnel(client: client, host: host, port: port, reason: reason)
        case .tunnel, .plain:
            deny(client: client, host: host, port: port, reason: reason)
        }
        return nil
    }

    /// Reaches an admitted external `name` through the outer proxy, which
    /// looks the name up on its own network: rv can't hold it to the
    /// addresses rv checked. What rv still refuses is a name that is private
    /// by definition, and one that this machine's resolver places anywhere
    /// but on the public internet, as a company's internal names are. A name
    /// this machine can't look up goes on: there is often no resolver.
    static func dial(
        name: String, port: Int, through server: EgressOuterProxy.Server, plain: Bool,
        glance: (String, Int) -> [EgressDialCandidate], resolve: (String, Int) -> [EgressDialCandidate],
        connect: (EgressDialCandidate) -> Int32? = connectCandidate
    ) -> DialOutcome {
        guard EgressOuterProxy.isPrivateName(name) == false else { return .addressFiltered }
        let answer = glance(name, port)
        guard answer.isEmpty || externalAnswerAdmitted(answer, allowedIPs: nil) else { return .addressFiltered }
        for candidate in resolve(server.host, server.port) {
            guard let fd = connect(candidate), let upstream = OwnedDescriptor(fd) else { continue }
            guard plain || openTunnel(upstream.raw, to: name, port: port, login: server.login) else {
                return .outerProxyRefused
            }
            return .connected(upstream.release())
        }
        return .connectFailed
    }

    /// Asks the outer proxy on `fd` for a tunnel. Anything but a plain 2xx
    /// head is a refusal; so are bytes after it, since every client rv
    /// relays for (TLS, HTTP) speaks first.
    private static func openTunnel(_ fd: Int32, to name: String, port: Int, login: String?) -> Bool {
        suppressSIGPIPE(fd)
        setTimeout(fd, seconds: tunnelTimeout)
        defer { setTimeout(fd, seconds: 0) }
        let authority = "\(name):\(port)"
        let credential = login.map { "Proxy-Authorization: \($0)\r\n" } ?? ""
        guard writeAll(fd, bytes: Array("CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n\(credential)\r\n".utf8)),
            case .success(let header, let leftover) = readHeaders(
                fd, maximumBytes: 65_536, within: TimeInterval(tunnelTimeout)),
            leftover.isEmpty
        else { return false }
        let status = header.prefix { $0 != "\r\n" }.split(separator: " ", maxSplits: 2)
        return status.count >= 2 && status[0].hasPrefix("HTTP/1.") && status[1].count == 3 && status[1].hasPrefix("2")
    }
}
