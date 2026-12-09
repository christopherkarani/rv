/// Publish guard presets (plan piece 5.1): a call that publishes, yanks or
/// changes owners on a package or image registry asks; a call that mints a
/// registry token stops; everything else (installs, pulls, audits) passes
/// and is logged. Matched on host, method and path, so it needs no body.
///
/// Endpoints, checked Dec 2026 against each registry's own docs:
/// - npm (`registry.npmjs.org`): publish, deprecate, version unpublish and
///   owner changes are `PUT /<pkg>[/-rev/<rev>]`; whole unpublish is
///   `DELETE /<pkg>/-rev/<rev>`; `PUT|DELETE /-/package/<pkg>/dist-tags/<tag>`.
///   `POST /-/npm/v1/tokens` and `PUT /-/user/org.couchdb.user:<name>` mint
///   tokens. `npm audit` POSTs to `/-/npm/v1/security/...` and passes.
/// - PyPI: `POST upload.pypi.org/legacy/` (`:action=file_upload`), and
///   the same on `test.pypi.org`.
/// - crates.io: `PUT /api/v1/crates/new`, `DELETE .../{version}/yank`,
///   `PUT .../{version}/unyank`, `PUT|DELETE /api/v1/crates/{name}/owners`;
///   `PUT /api/v1/me/tokens` mints a token.
/// - RubyGems: `POST /api/v1/gems`, `DELETE /api/v1/gems/yank`,
///   `POST|DELETE /api/v1/gems/{name}/owners`; `/api/v1/api_key` returns or
///   creates an API key.
/// - Container registries (OCI distribution): `PUT /v2/<name>/manifests/<ref>`
///   publishes a tag and `DELETE /v2/<name>/manifests|blobs/...` removes one.
///   Blob uploads (`POST|PATCH|PUT /v2/<name>/blobs/uploads/...`) pass and
///   are logged: nothing is published until the manifest lands, so the push
///   asks once, not once per layer.
public enum PublishRegistry: String, Sendable, Hashable, CaseIterable {
    case npm, pypi, crates, rubygems, container

    /// The registry `host` belongs to, or nil.
    public static func of(host: String) -> PublishRegistry? {
        let host = host.lowercased()
        switch host {
        case "registry.npmjs.org", "registry.yarnpkg.com": return .npm
        case "upload.pypi.org", "test.pypi.org": return .pypi
        case "crates.io": return .crates
        case "rubygems.org": return .rubygems
        case "ghcr.io", "registry-1.docker.io", "index.docker.io", "docker.io", "quay.io", "public.ecr.aws", "gcr.io":
            return .container
        default:
            if host.hasSuffix(".gcr.io") || host.hasSuffix("-docker.pkg.dev") || host.hasSuffix(".azurecr.io") {
                return .container
            }
            // `<account>.dkr.ecr.<region>.amazonaws.com`
            if host.hasSuffix(".amazonaws.com"), host.contains(".dkr.ecr.") { return .container }
            return nil
        }
    }
}

public enum PublishGuard {
    /// Nil when `host` is no registry rv guards. `path` is the raw request
    /// path without its query. It is percent-decoded once, as the registry
    /// does, before matching; npm's scoped names keep their `%2f`. A path
    /// that could be read more than one way (double encoding, a bad escape,
    /// an encoded `/` elsewhere, dot or empty segments) asks.
    public static func verdict(host: String, method: String, path: String) -> EdgeVerdict? {
        guard let registry = PublishRegistry.of(host: host) else { return nil }
        let method = method.uppercased()
        let line = "\(method) \(host.lowercased())\(path)"
        let ask = { (what: String) in EdgeVerdict.ask(EdgeAsk(summary: "\(what) (\(line))", binding: .exactRequest)) }
        let mint = { (what: String) in EdgeVerdict.stop(reason: "\(what) would put a new registry token in the box (\(line))") }
        guard var segments = decodedSegments(path, keepEncodedSlash: registry == .npm) else {
            return ask("a registry call to a path rv can't read one way only")
        }
        if registry == .rubygems, var last = segments.last {
            // Rails routes take a format suffix: `/api/v1/gems.json` is a push.
            for suffix in [".json", ".yaml", ".yml", ".xml"] where last.hasSuffix(suffix) {
                last.removeLast(suffix.count)
                segments[segments.count - 1] = last
                break
            }
        }
        if ["GET", "HEAD", "OPTIONS"].contains(method) {
            // RubyGems answers a GET of the key endpoint with the account's key.
            if registry == .rubygems, segments.joined(separator: "/").hasPrefix("api/v1/api_key") {
                return mint("reading the RubyGems API key")
            }
            return .pass(log: line)
        }
        switch registry {
        case .npm:
            if segments.starts(with: ["-", "npm", "v1", "security"]) { return .pass(log: line) }
            if segments.starts(with: ["-", "npm", "v1", "tokens"]) || segments.starts(with: ["-", "user"]) {
                return mint("an npm login or token")
            }
            if segments.starts(with: ["-", "package"]), segments.contains("dist-tags") { return ask("npm dist-tag change") }
            return ask(method == "DELETE" ? "npm unpublish" : "npm publish, deprecate or owner change")
        case .pypi:
            return segments.first == "legacy" ? ask("PyPI upload") : .pass(log: line)
        case .crates:
            if segments.starts(with: ["api", "v1", "me", "tokens"]) { return mint("a crates.io token") }
            guard segments.starts(with: ["api", "v1", "crates"]) else { return .pass(log: line) }
            if segments.count == 4, segments[3] == "new" { return ask("cargo publish") }
            if segments.last == "yank" || segments.last == "unyank" { return ask("crate yank or unyank") }
            if segments.last == "owners" { return ask("crate owner change") }
            return .pass(log: line)
        case .rubygems:
            if segments.starts(with: ["api", "v1", "api_key"]) || segments.starts(with: ["api", "v1", "oidc"]) {
                return mint("a RubyGems API key")
            }
            guard segments.starts(with: ["api", "v1", "gems"]) else { return .pass(log: line) }
            if segments.count == 3 || segments[3] == "yank" { return ask(method == "DELETE" ? "gem yank" : "gem push") }
            if segments.last == "owners" { return ask("gem owner change") }
            return .pass(log: line)
        case .container:
            guard segments.first == "v2", segments.count >= 3 else { return .pass(log: line) }
            // Image names may hold any number of segments; any `manifests`
            // after `v2` asks rather than guess where the name ends.
            if segments.dropFirst().contains("manifests") { return ask(method == "DELETE" ? "image tag deletion" : "image push") }
            if method == "DELETE", segments.dropFirst().contains("blobs") { return ask("image blob deletion") }
            return .pass(log: line)
        }
    }

    /// Path segments after the leading `/`, each percent-decoded once and
    /// lowercased, one trailing `/` ignored. Nil when the path is not read
    /// one way only: no leading `/`, an empty, `.` or `..` segment, a bad
    /// escape, an escape that decodes to `%` (double encoding), to `/`
    /// (except npm's scope separator, kept as `%2f`), to a control byte,
    /// `\` or `;`, or bytes that are not UTF-8.
    static func decodedSegments(_ path: String, keepEncodedSlash: Bool) -> [String]? {
        guard path.hasPrefix("/") else { return nil }
        var parts = path.utf8.dropFirst().split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        if parts.count > 1, parts.last?.isEmpty == true { parts.removeLast() }
        if parts.count == 1, parts[0].isEmpty { return [""] }
        var segments: [String] = []
        for part in parts {
            guard part.isEmpty == false, let bytes = percentDecodedOnce(Array(part), keepEncodedSlash: keepEncodedSlash),
                let text = String(validating: bytes, as: UTF8.self), text != ".", text != ".."
            else { return nil }
            segments.append(text.lowercased())
        }
        return segments
    }

    static func percentDecodedOnce(_ bytes: [UInt8], keepEncodedSlash: Bool) -> [UInt8]? {
        var out: [UInt8] = []
        var index = 0
        while index < bytes.count {
            var byte = bytes[index]
            if byte == UInt8(ascii: "%") {
                guard index + 2 < bytes.count, let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2])
                else { return nil }
                byte = high << 4 | low
                index += 3
                if byte == UInt8(ascii: "/") {
                    guard keepEncodedSlash else { return nil }
                    out += Array("%2f".utf8)
                    continue
                }
                if byte == UInt8(ascii: "%") { return nil }
            } else {
                index += 1
            }
            guard byte >= 0x20, byte != 0x7F, byte != UInt8(ascii: "\\"), byte != UInt8(ascii: ";") else { return nil }
            out.append(byte)
        }
        return out
    }

    static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
