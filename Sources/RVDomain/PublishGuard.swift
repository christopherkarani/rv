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
    /// path without its query: npm's scoped names keep their `%2f`.
    public static func verdict(host: String, method: String, path: String) -> EdgeVerdict? {
        guard let registry = PublishRegistry.of(host: host) else { return nil }
        let method = method.uppercased()
        let line = "\(method) \(host.lowercased())\(path)"
        let ask = { (what: String) in EdgeVerdict.ask(EdgeAsk(summary: "\(what) (\(line))", binding: .exactRequest)) }
        let mint = { (what: String) in EdgeVerdict.stop(reason: "\(what) would put a new registry token in the box (\(line))") }
        if ["GET", "HEAD", "OPTIONS"].contains(method) {
            // RubyGems answers a GET of the key endpoint with the account's key.
            if registry == .rubygems, path.lowercased().hasPrefix("/api/v1/api_key") { return mint("reading the RubyGems API key") }
            return .pass(log: line)
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map { $0.lowercased() }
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
            guard segments.first == "v2", segments.count >= 4 else { return .pass(log: line) }
            let kind = segments[segments.count - 2]
            if kind == "manifests" { return ask(method == "DELETE" ? "image tag deletion" : "image push") }
            if method == "DELETE", kind == "blobs" { return ask("image blob deletion") }
            return .pass(log: line)
        }
    }
}
