import RVEgress

/// Node's own `fetch` and `http` read the proxy variables only with this
/// set. Without it an agent's script dials out itself and fails, since the
/// proxy is the only way out (a box on 26 Dec 2026).
let nodeProxySwitch = (name: "NODE_USE_ENV_PROXY", value: "1")

/// Per-runtime proxy URL for one cage environment: the runtime's
/// loopback port plus, when the supervisor minted one for this runtime,
/// the credential as URL userinfo. Stock HTTP clients send `*_PROXY`
/// userinfo as Basic `Proxy-Authorization`, which the credentialed proxy
/// authenticates against that runtime's grant alone
/// (`EgressProxy.proxyCredentialToken`); a sibling runtime holds a
/// different token and is judged against its own grant. This is
/// credential separation, not secrecy: the token rides the process
/// environment, and the production (coarse sysctl-read) profile lets a
/// same-uid sibling read it via KERN_PROCARGS2. Today every grant is
/// the same `.publicHTTPS` policy, so harvesting a token grants no
/// wider egress — but per-runtime policy differentiation must not ship
/// until the per-MIB/pidinfo posture (or a dedicated uid) makes the
/// token unreadable across cages. A missing or non-userinfo-safe
/// credential stamps the port-only shape instead: open-mode proxies keep
/// working unchanged, while credentialed proxies answer 407
/// (`denied-credential`, fail closed) rather than admitting.
func egressProxyURL(port: Int, credential: EgressProxyCredential?) -> String {
    guard let raw = credential?.rawValue, isEmbeddableProxyCredential(raw) else {
        return "http://127.0.0.1:\(port)"
    }
    return "http://\(raw):\(EgressProxyCredential.urlPassword)@127.0.0.1:\(port)"
}

/// Tokens safe to embed as proxy-URL userinfo verbatim: non-empty,
/// short, RFC 3986 unreserved characters only. Minted credentials are
/// lowercase hex and always pass. Anything else — notably `@`, `/`,
/// `:`, `?`, `#`, `%`, whitespace, or non-ASCII — would rewrite the URL
/// authority or smuggle a second field, so it falls back to the
/// port-only shape instead of percent-encoding: there is no decode gap
/// because the proxy compares the exact presented token.
private func isEmbeddableProxyCredential(_ raw: String) -> Bool {
    guard raw.isEmpty == false, raw.utf8.count <= 256 else { return false }
    return raw.allSatisfy { character in
        guard let ascii = character.asciiValue else { return false }
        return ascii.isEmbeddableProxyCredentialByte
    }
}

private extension UInt8 {
    var isEmbeddableProxyCredentialByte: Bool {
        switch self {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E:
            return true
        default:
            return false
        }
    }
}

/// GUD-2-6 re-stamp rule: substitute the live per-runtime proxy binding
/// into a retained (frozen) environment at dispatch.
///
/// Preparation freezes with no proxy (`egressProxyPort: nil`: no
/// runtime exists yet, so no proxy is minted), and dispatch executes
/// what preparation froze — except the proxy binding, which belongs to
/// the live runtime, not the frozen bytes. Rotation mid-preparation is
/// safe by construction: frozen proxy entries (a stale port, a stale
/// credential, a future prepare change) are stripped and the live
/// values stamped. A nil or invalid port stamps nothing: without a
/// proxy the cage has no route out at all (fail closed). Non-proxy
/// entries pass through byte for byte, in order.
func restampEgressProxyVariables(
    _ frozen: [String],
    port: Int?,
    credential: EgressProxyCredential? = nil
) -> [String] {
    var kept = frozen.filter { entry in
        guard let mark = entry.firstIndex(of: "=") else { return true }
        return restampedProxyNames.contains(String(entry[..<mark]).uppercased()) == false
    }
    guard let port, (1...65535).contains(port) else { return kept }
    let proxy = egressProxyURL(port: port, credential: credential)
    kept.append("HTTPS_PROXY=\(proxy)")
    kept.append("HTTP_PROXY=\(proxy)")
    kept.append("https_proxy=\(proxy)")
    kept.append("http_proxy=\(proxy)")
    kept.append("NO_PROXY=localhost,127.0.0.1,::1")
    kept.append("no_proxy=localhost,127.0.0.1,::1")
    if kept.contains(where: { $0.hasPrefix("\(nodeProxySwitch.name)=") }) == false {
        kept.append("\(nodeProxySwitch.name)=\(nodeProxySwitch.value)")
    }
    return kept
}

/// Proxy-variable names the re-stamp owns (uppercased for a
/// case-insensitive match): the six the live path stamps, plus
/// `ALL_PROXY`, which the live path never emits but a stale or foreign
/// frozen entry must not smuggle past dispatch as a second route.
private let restampedProxyNames: Set<String> = [
    "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY",
]
