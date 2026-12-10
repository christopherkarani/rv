/// Hosts rv knows as developer hosts: package registries, code hosts and
/// agent model APIs. Requests to them pass without a byte count (the key
/// rules still apply where rv holds the key). Matched as the host itself
/// or any subdomain of an entry. Shared clouds are named by the exact
/// service an agent needs (`generativelanguage.googleapis.com`), never by
/// the whole cloud: `storage.googleapis.com` takes anyone's uploads.
public enum KnownDeveloperHosts {
    public static let suffixes: Set<String> = [
        // Code hosts.
        "github.com", "githubusercontent.com", "githubassets.com", "ghcr.io", "gitlab.com", "bitbucket.org",
        // Package registries.
        "npmjs.org", "npmjs.com", "yarnpkg.com", "pypi.org", "pythonhosted.org", "crates.io", "rubygems.org",
        "golang.org", "go.dev", "maven.org", "gradle.org", "nuget.org", "packagist.org", "hex.pm",
        "pub.dev", "cocoapods.org", "swift.org", "docker.io", "docker.com", "quay.io",
        // Agent model APIs and their sign-in hosts. Google's: the Gemini
        // API, Antigravity's code-assist API and the token endpoint only.
        "anthropic.com", "claude.ai", "claude.com", "openai.com", "chatgpt.com",
        "generativelanguage.googleapis.com", "cloudcode-pa.googleapis.com", "oauth2.googleapis.com",
        // OS packages and toolchains.
        "debian.org", "ubuntu.com", "alpinelinux.org", "fedoraproject.org", "rust-lang.org", "nodejs.org",
    ]

    public static func contains(_ host: String) -> Bool {
        var host = host.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        if suffixes.contains(host) { return true }
        var rest = Substring(host)
        while let dot = rest.firstIndex(of: ".") {
            rest = rest[rest.index(after: dot)...]
            if suffixes.contains(String(rest)) { return true }
        }
        return false
    }
}

/// The unit an upload is counted under: a name's registrable domain
/// (`a.paste.example` and `b.paste.example` are one `paste.example`), an
/// IPv4 literal's /24, and every IPv6 literal together. Spreading an
/// upload over subdomains or neighbouring addresses buys nothing.
///
/// The public-suffix list is a small built-in one (`co.uk`, `com.au`, ...).
/// A suffix it lacks only makes a count coarser (all of `foo.xx` together),
/// which asks sooner, never later.
public enum UploadSite {
    static let twoLabelSuffixes: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "ltd.uk", "plc.uk", "net.uk",
        "com.au", "net.au", "org.au", "edu.au", "gov.au", "co.nz", "org.nz", "net.nz",
        "co.jp", "ne.jp", "or.jp", "ac.jp", "go.jp", "co.kr", "or.kr", "com.cn", "net.cn", "org.cn",
        "com.hk", "com.sg", "com.tw", "co.in", "net.in", "org.in", "co.za", "com.br", "net.br",
        "com.mx", "com.ar", "com.tr", "co.il", "com.ua", "co.id", "com.my", "com.ph", "com.vn",
    ]

    /// Every IPv6 literal counts here.
    public static let ipv6 = "[ipv6]"

    public static func of(_ host: String) -> String {
        var text = host.lowercased()
        while text.hasSuffix(".") { text.removeLast() }
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        if let address = parseIPv4(text), address.bytes.count == 4 {
            let b = address.bytes
            return "\(b[0]).\(b[1]).\(b[2]).0/24"
        }
        if text.contains(":") { return ipv6 }
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 2 else { return text }
        let lastTwo = labels.suffix(2).joined(separator: ".")
        return labels.suffix(twoLabelSuffixes.contains(lastTwo) ? 3 : 2).joined(separator: ".")
    }
}

/// Bytes a project's boxes have sent to hosts rv hasn't seen (plan piece
/// 4.5). Small requests pass and are logged. Counted per site
/// (``UploadSite``, so subdomains and neighbouring addresses share one
/// count) and across every unknown site together:
/// - The first time the boxes of one project have sent one site more than
///   ``threshold`` bytes, rv asks once about that site; the answer holds
///   for it for the rest of the project's life.
/// - The first time they have sent all unknown sites together more than
///   ``budget`` bytes (many small uploads spread over many sites), rv asks
///   once about uploads to new hosts at all. A yes leaves only the
///   per-site asks; a no refuses every site not already allowed.
///
/// Counting needs no decryption: it is the bytes the proxy relays toward
/// the host, TLS records included.
///
/// A value type: the proxy holds one per project (agents in one project
/// share one VM) and feeds it every relayed write.
public struct UnknownHostUploadMeter: Sendable, Equatable {
    public static let threshold = 256 * 1024
    /// The key of the all-sites ask; never a site (it has no dot).
    public static let allSites = "*"

    public enum Answer: Sendable, Equatable {
        case allowed
        case refused
    }

    public enum Event: Sendable, Equatable {
        /// A developer host rv knows: not counted.
        case known
        /// Still under both limits: pass and log the site's running total.
        case counting(total: Int)
        /// This write takes the site past ``threshold`` for the first time:
        /// hold it and ask about the site now.
        case askNow(total: Int)
        /// This write takes all unknown sites past ``budget`` for the first
        /// time: hold it and ask about uploads to new hosts now.
        case askAllNow(total: Int)
        /// Asked already (about the site, or about all sites) and not
        /// answered: keep holding.
        case awaitingAnswer
        /// The user said yes for this site in this project.
        case allowed
        /// The user said no (to this site, or to all sites): refuse.
        case refused
    }

    public let threshold: Int
    /// Bytes to all unknown sites together before the all-sites ask.
    public let budget: Int
    /// Bytes per site (``UploadSite``).
    public private(set) var sent: [String: Int] = [:]
    /// Bytes to every unknown site not answered for, together.
    public private(set) var sentToAll = 0
    /// Keys asked and not answered: sites, or ``allSites``.
    public private(set) var asked: Set<String> = []
    public private(set) var answers: [String: Answer] = [:]

    /// `budget` defaults to four times `threshold`.
    public init(threshold: Int = Self.threshold, budget: Int? = nil) {
        self.threshold = threshold
        let (four, overflow) = threshold.multipliedReportingOverflow(by: 4)
        self.budget = budget ?? (overflow ? .max : four)
    }

    /// The key an ask about `host` is filed under: its site, or
    /// ``allSites`` when that is what this event asks about.
    public static func askKey(host: String, event: Event) -> String {
        if case .askAllNow = event { return allSites }
        return UploadSite.of(host)
    }

    /// Counts `bytes` sent toward `host` and says what to do with them.
    public mutating func record(host: String, bytes: Int) -> Event {
        guard KnownDeveloperHosts.contains(host) == false else { return .known }
        let site = UploadSite.of(host)
        switch answers[site] {
        case .allowed?: return .allowed
        case .refused?: return .refused
        case nil: break
        }
        if asked.contains(site) { return .awaitingAnswer }
        switch answers[Self.allSites] {
        case .refused?: return .refused
        case nil where asked.contains(Self.allSites): return .awaitingAnswer
        default: break
        }
        let siteTotal = Self.adding(sent[site] ?? 0, bytes)
        sent[site] = siteTotal
        sentToAll = Self.adding(sentToAll, bytes)
        if siteTotal > threshold {
            asked.insert(site)
            return .askNow(total: siteTotal)
        }
        if answers[Self.allSites] == nil, sentToAll > budget {
            asked.insert(Self.allSites)
            return .askAllNow(total: sentToAll)
        }
        return .counting(total: siteTotal)
    }

    private static func adding(_ total: Int, _ bytes: Int) -> Int {
        let sum = total.addingReportingOverflow(max(0, bytes))
        return sum.overflow ? Int.max : sum.partialValue
    }

    /// Records the user's answer for `key`: a host (filed under its site),
    /// or ``allSites``. Answers for a key never asked are kept too.
    public mutating func answer(_ answer: Answer, for key: String) {
        let key = key == Self.allSites ? key : UploadSite.of(key)
        answers[key] = answer
        asked.remove(key)
    }

    /// The ask a write to `host` waits on now: its site's, else the
    /// all-sites one; nil when neither is open.
    public func pendingKey(host: String) -> String? {
        let site = UploadSite.of(host)
        if asked.contains(site) { return site }
        return asked.contains(Self.allSites) && answers[Self.allSites] == nil ? Self.allSites : nil
    }

    /// The bytes counted for `host`'s site so far.
    public func sent(to host: String) -> Int { sent[UploadSite.of(host)] ?? 0 }

    /// What the user reads when ``Event/askNow(total:)`` fires.
    public static func question(host: String, total: Int) -> String {
        "The box has sent \(total / 1024) KB to \(host), a host rv hasn't seen. Let this project keep sending to it?"
    }

    /// What the user reads when ``Event/askAllNow(total:)`` fires.
    public static func allSitesQuestion(host: String, total: Int) -> String {
        "The box has sent \(total / 1024) KB in all to hosts rv hasn't seen, now \(host). "
            + "Let this project keep uploading to new hosts?"
    }
}

/// The one line rv prints when a box tries a destination it has no route
/// to (plan piece 4.6): the local network, or raw ssh. Built only from
/// what the box itself supplied (an address literal it typed, a port), so
/// it tells the box nothing about the host's network or resolver.
public enum EgressNoRoute {
    public static let lan =
        "rv: the box has no route to your local network; run this outside the box, or ask the user to."
    public static let ssh =
        "rv: the box has no raw ssh; use an https remote (rv holds the key), or run this outside the box."

    /// The line for a CONNECT or dial to `host:port`, or nil when neither applies.
    public static func line(host: String, port: Int) -> String? {
        if port == 22 { return ssh }
        return isLocalNetworkLiteral(host) ? lan : nil
    }

    /// A private, shared, link-local or loopback address literal, or an
    /// mDNS `.local` name. Names that merely resolve privately are not
    /// named here (that would tell the box what the host's resolver knows).
    public static func isLocalNetworkLiteral(_ host: String) -> Bool {
        var text = host.lowercased()
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        if text.hasSuffix(".local") || text.hasSuffix(".local.") { return true }
        guard let address = parseIPv4(text) ?? parseIPv6(text) else { return false }
        return address.isPublicGlobal == false
    }
}
