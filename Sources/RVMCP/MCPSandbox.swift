#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import Synchronization

/// What a caged server may dial on loopback besides its `sandbox.hosts` proxy.
public enum MCPCageReach: Sendable, Equatable {
    case standard
    /// The secrets gateway its placeholders are spent through.
    case secretsGateway(port: Int)
}

/// Seatbelt cage for upstream MCP servers that set `sandbox` in mcp.json.
/// Allow-default (so npx/uvx/node work) with writes confined to a scratch
/// directory, temp and package caches, and reads of credential stores and
/// other hosts' MCP configs denied. Not a deny-default runtime cage.
public enum MCPSandbox {
    public static let sandboxExec = "/usr/bin/sandbox-exec"

    /// Whether serve cages local servers on this host: Seatbelt on macOS;
    /// on Linux, Landlock and a seccomp socket filter on a kernel that has
    /// both (6.7 or later) with `rv-isolation-exec` installed. Elsewhere
    /// bare servers run uncaged, and sandboxed ones, or every local one
    /// under an organization's `requireSandbox`, are refused.
    #if os(macOS)
    public static let enforced = true
    #elseif os(Linux)
    public static let enforced = MCPLinuxCage.isRequired(linuxSupport)
    #else
    public static let enforced = false
    #endif

    /// Why this host has no cage, for the messages that refuse without one.
    public static var unavailability: String {
        #if os(Linux)
        if case .unavailable(let unavailable) = linuxSupport { return unavailable.reason }
        #endif
        return "it needs macOS, or Linux 6.7 or later"
    }

    static let defaultWritable = ["~/.npm", "~/.cache", "~/Library/Caches"]
    /// Inside a default write root but never writable: the judge's Core ML
    /// e5rt caches (rvd's and the pool workers'), which Core ML loads the
    /// judge's compiled bundle from.
    static let deniedWrites = RVWiringPaths.coreMLCacheOwners.map { "~/Library/Caches/\($0)" }
    /// Paths `profile` allows even when `policy.writable` is empty.
    static let seatbeltWriteRoots = ["/private/tmp", "/private/var/folders", "/dev"]

    /// Write paths a present sandbox still allows. Trust and import show this
    /// list. `~` is this home when `home` is set, so the review names the
    /// directory serve will expand. Temp is only `/private/tmp` and
    /// `/private/var/folders`, not whatever `TMPDIR` is at serve.
    public static func disclosedWritePaths(
        server name: String, policy: MCPSandboxPolicy, home: String? = nil
    ) -> [String] {
        func show(_ path: String) -> String {
            guard let home, path.hasPrefix("~/") else { return path }
            return home + String(path.dropFirst(1))
        }
        #if os(Linux)
        return [show("~/.cache/rv-mcp/\(name)")] + landlockSharedRoots + linuxDefaultWritable.map(show) + policy.writable
        #else
        let scratch = show("~/Library/Caches/rv-mcp/\(name)")
        return [scratch] + seatbeltWriteRoots + defaultWritable.map(show) + policy.writable
        #endif
    }

    static let deniedReads = [
        "~/.ssh", "~/.aws", "~/.gnupg", "~/.kube", "~/.docker", "~/.config/gh", "~/.config/gcloud", "~/.azure",
        "~/Library/Keychains", "~/Library/Cookies", "~/Library/Application Support/Google/Chrome",
        "~/Library/Application Support/Firefox", "~/Library/Application Support/BraveSoftware",
        "~/.claude.json", "~/.codex", "~/.cursor", "~/.codeium", "~/.gemini", "~/.config/opencode",
        "~/.local/share/opencode", "~/Library/Application Support/Claude", "~/.netrc", "~/.npmrc", "~/.pypirc",
    ]

    /// Allowlist proxies for `sandbox.hosts`, by server; they live as long
    /// as `rv mcp serve`, or until the server is planned again.
    static let proxies = Mutex<[(server: String, proxy: EgressProxy)]>([])

    /// Stops every proxy this process started; called when serve exits.
    public static func stopProxies() {
        proxies.withLock { running in
            running.forEach { $0.proxy.stop() }
            running = []
        }
    }

    /// `proxy` is the one `server`'s launch uses now: one planned earlier
    /// for it (a launch that went away and is being started again) is
    /// stopped.
    static func track(_ proxy: EgressProxy, server: String) {
        let earlier = proxies.withLock { running -> [EgressProxy] in
            let replaced = running.filter { $0.server == server }.map(\.proxy)
            running.removeAll { $0.server == server }
            running.append((server, proxy))
            return replaced
        }
        earlier.forEach { $0.stop() }
    }

    /// Stops and forgets `server`'s proxy: the launch planned with it will
    /// not run (its plan failed, or serve stopped before it started).
    static func stopProxies(server: String) {
        let stopped = proxies.withLock { running -> [EgressProxy] in
            let named = running.filter { $0.server == server }.map(\.proxy)
            running.removeAll { $0.server == server }
            return named
        }
        stopped.forEach { $0.stop() }
    }

    /// The proxy credential a caged launch carries in its proxy URL, so the
    /// gateway can scrub it from anything the server echoes back.
    public static func proxyCredential(in environment: [String: String]) -> String? {
        guard let url = environment["HTTPS_PROXY"], url.hasPrefix("http://"),
            let at = url.firstIndex(of: "@")
        else { return nil }
        let credential = String(url[url.index(url.startIndex, offsetBy: "http://".count)..<at])
        return credential.isEmpty ? nil : credential
    }

    /// The planner hook `rv mcp serve` passes to `MCPLaunchPlanner.plan`.
    /// `denied` hears each CONNECT a `sandbox.hosts` proxy refuses.
    /// `enforced` is whether this platform can build the cage; without it
    /// a server that asks for one is refused, never run bare.
    /// `notice` hears what rv says about a cage it built (on Linux, what
    /// the kernel's Landlock leaves open); it goes to stderr by default.
    /// `enforcement` is the configuration's effective answer per server
    /// (`MCPConfiguration.sandboxEnforcement(for:integrity:)`); `audited` must record
    /// each audit pass durably and return false when it could not.
    /// A server that asks for a sandbox where rv cannot build one is
    /// refused, never run bare. `rv mcp list` asks the same question.
    package static func refusesUncaged(_ definition: MCPServerDefinition, enforced: Bool = MCPSandbox.enforced) -> Bool {
        definition.sandbox != nil && enforced == false
    }

    public static func apply(
        configDirectory: URL, home: URL, enforced: Bool = MCPSandbox.enforced,
        notice: @escaping @Sendable (String) -> Void = { MCPGatewayRuntime.writeStderrLine($0 + "\n") },
        denied: @escaping @Sendable (String, EgressProxyDenial) -> Void = { _, _ in },
        enforcement: @escaping @Sendable (MCPServerDefinition) -> MCPSandboxEnforcement = { _ in .enforce },
        audited: @escaping @Sendable (String, EgressProxyDenial) -> Bool = { _, _ in false }
    ) -> (MCPServerDefinition, MCPUpstreamLaunch, MCPCageReach) -> Result<MCPUpstreamLaunch, MCPLaunchError> {
        { definition, launch, reach in
            guard let policy = definition.sandbox else { return .success(launch) }
            guard refusesUncaged(definition, enforced: enforced) == false else {
                return .failure(.sandbox(MCPPlatformSupport.sandboxUnenforced(server: definition.name)))
            }
            #if os(macOS)
            let scratch = home.appendingPathComponent("Library/Caches/rv-mcp/\(definition.name)", isDirectory: true)
            let temporary = launch.environment["TMPDIR"] ?? NSTemporaryDirectory()
            guard let pinned = pinExistingAncestors(scratch.path) else {
                return .failure(.sandbox(scratchCreationFailure(scratch.path)))
            }
            if let widened = unreviewedWrite(
                policy: policy, scratch: scratch.path, home: home.path, temporaryDirectory: temporary,
                scratchMustExist: false)
            {
                return .failure(.sandbox(widened))
            }
            if let widened = unreviewedHome(home.path) {
                return .failure(.sandbox(widened))
            }
            var proxied: (port: Int, credential: String)?
            if policy.hosts.isEmpty == false {
                let server = definition.name
                let credential = proxyCredential()
                let proxy = hostsProxy(
                    server: server, hosts: policy.hosts, allowedIPs: policy.allowedIPs,
                    enforcement: enforcement(definition), credential: credential, denied: denied, audited: audited)
                guard case .success(let port) = proxy.start() else {
                    return .failure(.sandbox("could not start the egress proxy for \(server)"))
                }
                track(proxy, server: server)
                proxied = (port, credential)
            }
            let network = cageNetwork(launch.environment, proxy: proxied, reach: reach)
            guard createPinned(scratch.path, pinned: pinned) else {
                return .failure(.sandbox(scratchCreationFailure(scratch.path)))
            }
            switch profile(
                policy: policy, scratch: scratch.path, home: home.path, configDirectory: configDirectory.path,
                temporaryDirectory: temporary, loopbackPorts: network.loopbackPorts)
            {
            case .failure(let error): return .failure(error)
            case .success(let text):
                // A profile sandbox-exec refuses would surface only as the
                // server's process exiting; name the cause before launch.
                if let reason = profileCompileError(text) {
                    return .failure(profileFailure(server: definition.name, reason: reason))
                }
                var caged = launch
                caged.environment = network.environment
                caged.executable = sandboxExec
                caged.arguments = ["-p", text, launch.executable] + launch.arguments
                caged.workingDirectory = scratch.path
                return .success(caged)
            }
            #elseif os(Linux)
            return applyLinux(
                definition: definition, launch: launch, policy: policy, configDirectory: configDirectory, home: home,
                notice: notice, denied: denied, enforcement: enforcement(definition), audited: audited)
            #else
            return .failure(.sandbox(MCPPlatformSupport.sandboxUnenforced(server: definition.name)))
            #endif
        }
    }

    /// The `sandbox.hosts` allowlist proxy for one server. In audit mode a
    /// host outside the list passes only after `audited` durably recorded it.
    static func hostsProxy(
        server: String, hosts: [String], allowedIPs: [String: EgressAllowedIPs],
        enforcement: MCPSandboxEnforcement, credential: String,
        denied: @escaping @Sendable (String, EgressProxyDenial) -> Void,
        audited: @escaping @Sendable (String, EgressProxyDenial) -> Bool
    ) -> EgressProxy {
        EgressProxy(
            policy: EgressHostPolicy(allowedHosts: Set(hosts), allowedIPs: allowedIPs, relaysLoopback: false),
            record: { denied(server, $0) }, clientCredential: credential,
            audit: enforcement == .audit ? EgressAuditMode(record: { audited(server, $0) }) : nil)
    }

    /// 32 random bytes, hex. The proxy requires this as `Proxy-Authorization`.
    static func proxyCredential() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// Points HTTP clients at the proxy; Node's fetch needs `NODE_USE_ENV_PROXY`.
    /// The credential is the userinfo of the proxy URL — the token-as-username
    /// convention the egress proxy parses — so clients send it as proxy basic
    /// auth. A process that can only dial 127.0.0.1 does not have it.
    public static func proxyEnvironment(_ base: [String: String], port: Int, credential: String) -> [String: String] {
        var environment = base
        let url = "http://\(credential):\(EgressProxyCredential.urlPassword)@127.0.0.1:\(port)"
        for key in ["HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY"] {
            environment[key] = url
            environment[key.lowercased()] = url
        }
        environment["NODE_USE_ENV_PROXY"] = "1"
        environment["NO_PROXY"] = nil
        environment["no_proxy"] = nil
        return environment
    }

    /// A caged server's environment and the loopback ports it may dial: its
    /// `sandbox.hosts` proxy, if it has one, and for placeholders the secrets
    /// gateway. The egress proxy does not relay loopback, so with both a
    /// base-URL request to the gateway must skip the proxy: `NO_PROXY` names
    /// the gateway's address, and nothing else.
    static func cageNetwork(
        _ base: [String: String], proxy: (port: Int, credential: String)?, reach: MCPCageReach
    ) -> (environment: [String: String], loopbackPorts: [Int]) {
        var environment = base
        var ports: [Int] = []
        if let proxy {
            environment = proxyEnvironment(environment, port: proxy.port, credential: proxy.credential)
            ports.append(proxy.port)
        }
        switch reach {
        case .standard: break
        case .secretsGateway(let port):
            if proxy != nil {
                environment["NO_PROXY"] = "127.0.0.1"
                environment["no_proxy"] = "127.0.0.1"
            }
            ports.append(port)
        }
        return (environment, ports)
    }

    public static func profile(
        policy: MCPSandboxPolicy, scratch: String, home: String, configDirectory: String, temporaryDirectory: String,
        loopbackPorts: [Int] = []
    ) -> Result<String, MCPLaunchError> {
        func expand(_ path: String) -> String {
            path.hasPrefix("~/") ? home + path.dropFirst(1) : path
        }
        let writable = [scratch, temporaryDirectory] + seatbeltWriteRoots
            + (defaultWritable + policy.writable).map(expand)
        if let widened = unreviewedWrite(
            policy: policy, scratch: scratch, home: home, temporaryDirectory: temporaryDirectory)
        {
            return .failure(.sandbox(widened))
        }
        let unreadable = deniedReads.map(expand) + [configDirectory]
        let writeAllow = paths(writable, denyTargets: false, writable: writable)
        // A denied-write path's ancestors are protected like a credential's:
        // renaming `~/Library/Caches` aside and a prepared tree into its
        // place would plant rvd's cache under a path its deny never named.
        guard let ancestors = credentialAncestors(unreadable + deniedWrites.map(expand), insideWriteRoots: writable)
        else {
            return .failure(.sandbox(
                "more than \(maximumCredentialAncestors) credential ancestors lie inside the write roots"))
        }
        let credentialDeny = "(deny file-read* file-write* file-link file-clone "
            + paths(unreadable, denyTargets: true, writable: writable) + symlinkDenies(unreadable) + ")"
        // `file-write*` does not cover `file-link` or `file-clone`, which
        // `(allow default)` would otherwise allow everywhere. A hard link
        // needs both of its ends allowed (checked live on macOS 27), so links
        // are allowed only among the write roots: package managers link
        // inside their caches.
        //
        // A file clone needs read on its source, so a credential file is
        // covered by the credential deny. A directory clone is checked only
        // at its top directory, and the kernel copies every file under it,
        // denied ones too: cloning `~/.config` would copy `~/.config/gh`. So
        // a directory outside the write roots is never cloned. File-by-file
        // copies and clones (`cp -c`, uv, Rust's `std::fs::copy`, Node's
        // `fs.cpSync`) are unaffected; only a raw `clonefile(2)` of such a
        // directory is refused. A credential ancestor inside a write root
        // (a home under the temp directory, a target under a cache) is named
        // one by one, refused a clone and a rename, so the credential is
        // neither copied nor moved out from under its deny. One that is
        // missing is refused a create too: a symlink, a link or directory
        // renamed onto it, or a hard link there would hold the credential
        // once its owner writes it. A plain `mkdir` there is refused with
        // them, since Seatbelt checks it as the same create as a directory
        // renamed in (probed); making one that exists still fails EEXIST.
        //
        // A hard link an uncaged process planted under a write root is not
        // seen by any path rule.
        var lines = [
            "(version 1)",
            "(allow default)",
            "(deny file-write*)",
            "(deny file-link)",
            "(allow file-write* " + writeAllow + ")",
            "(allow file-link " + writeAllow + ")",
            "(deny file-clone (require-all (vnode-type DIRECTORY) (require-not (require-any " + writeAllow + "))))",
        ]
        if ancestors.isEmpty == false {
            lines.append("(deny file-clone file-write-unlink file-write-create file-link " + ancestorFilters(ancestors) + ")")
        }
        lines.append(credentialDeny)
        // After the write allow, so it wins (last match): a caged server
        // must not plant a compiled bundle where rvd's judge loads from.
        lines.append("(deny file-write* file-link file-clone "
            + paths(deniedWrites.map(expand), denyTargets: true, writable: writable) + ")")
        // `KERN_PROCARGS2` hands a same-uid caller the exec-time arguments and
        // environment of any process that is not a platform binary: rv puts
        // a server's `secrets` there, and serve's own holds the host's
        // tokens. The kernel consults both a sysctl check (the name carries
        // the pid, so only a prefix matches) and a pidinfo check; refusing
        // both for every process outside this sandbox instance refuses the
        // read, while the server's own and its children's still work
        // (measured on macOS 27; `(target others)` alone did not refuse it).
        lines.append("(deny sysctl-read (sysctl-name-prefix \"kern.procargs\"))")
        lines.append("(deny process-info-pidinfo (require-not (target same-sandbox)))")
        // `proc_pidfdinfo` and `proc_pid_rusage` of another process hand back
        // its open-file paths and socket endpoints (no values). Refuse them
        // for every process outside this sandbox too; `proc_listpids` stays,
        // so pid and short command-name enumeration still works.
        lines.append("(deny process-info-pidfdinfo process-info-rusage (require-not (target same-sandbox)))")
        // LaunchServices starts what it opens outside the caller's sandbox,
        // and an Apple event can ask a running app to run a command outside
        // it (docs/security/runtime-boundary.md): either would undo every
        // rule above. The macOS guest profile denies the same two.
        lines.append("(deny lsopen)")
        lines.append("(deny appleevent-send)")
        // `hosts` is the stronger statement: with an allowlist the network is
        // caged to the proxy even if `network` was also set (the decoder
        // already refuses that combination; the profile must not depend on it).
        if policy.network == false || loopbackPorts.isEmpty == false {
            lines.append("(deny network*)")
            // Seatbelt network addresses accept only `*` or `localhost` as
            // the host; `127.0.0.1:<port>` fails to compile and the server
            // never starts.
            for port in loopbackPorts { lines.append("(allow network-outbound (remote tcp \"localhost:\(port)\"))") }
        }
        // No mach-lookup rule for the resolver: verified live on macOS that
        // (deny network*) alone makes getaddrinfo fail inside this profile
        // (the dnssd service deny neither helps nor is needed), and the live
        // cage test probes that a caged process cannot resolve names.
        return .success(lines.joined(separator: "\n"))
    }

    /// Shown when the scratch path cannot be pinned or created. The path is
    /// fielded once here. Callers that already field a reason do not use this.
    static func scratchCreationFailure(_ path: String) -> String {
        "could not create \(MCPDisplayedText.field(path))"
    }

    /// The real path when it is not the path the review named. `/tmp` and
    /// `/private/tmp` are the same directory. Any other symlink target is refused.
    static func unreviewedWrite(
        policy: MCPSandboxPolicy, scratch: String, home: String, temporaryDirectory: String,
        scratchMustExist: Bool = true
    ) -> String? {
        func expand(_ path: String) -> String {
            path.hasPrefix("~/") ? home + path.dropFirst(1) : path
        }
        // createPinned records the leaf it created and that leaf's parent.
        // Moving the leaf inode into a planted rv-mcp/<server> keeps the
        // inode and changes the parent. A path that is simply gone is the
        // same swap with nothing planted there.
        if let recorded = createdLeafIdentity(scratch), leafIdentity(scratch) != recorded {
            let resolved = realPath(scratch)
            return "\(MCPDisplayedText.field(scratch)) resolves to \(MCPDisplayedText.field(resolved)), which was not the path reviewed"
        }
        if scratchMustExist, resolveExisting(scratch) == nil {
            // profile() runs after createPinned: a scratch that is not there
            // was never created under the held ancestors (or was swapped
            // away), so it is not a write root rv reviewed. apply()'s
            // pre-creation check passes scratchMustExist: false; the paths
            // check below still refuses a missing path that resolves through
            // a symlinked ancestor to a different tree.
            let resolved = realPath(scratch)
            if sameReviewedDirectory(scratch, resolved) {
                return "\(MCPDisplayedText.field(scratch)) resolves to \(MCPDisplayedText.field(resolved)), which was not the path reviewed"
            }
        }
        if let widened = unreviewedTemporary(temporaryDirectory) {
            return widened
        }
        let writable = [scratch, temporaryDirectory] + seatbeltWriteRoots
            + (defaultWritable + policy.writable).map(expand)
        return unreviewedWrite(paths: writable)
    }

    /// `TMPDIR` is a write root only when it is `/private/tmp`,
    /// `/private/var/folders`, or a directory inside one of those. A concrete
    /// path the review never named is refused. A path C `realpath` cannot
    /// resolve is refused too: a missing middle component must not be glued
    /// back on, `..` and all, and emitted as an allow.
    static func unreviewedTemporary(_ path: String) -> String? {
        guard let existing = resolveExisting(path) else {
            return "\(MCPDisplayedText.field(path)) resolves to \(MCPDisplayedText.field(path)), which was not the path reviewed"
        }
        let resolved = tmpAlias(existing)
        let roots = ["/private/tmp", "/private/var/folders"]
        if roots.contains(where: { resolved == $0 || resolved.hasPrefix($0 + "/") }) {
            return nil
        }
        return "\(MCPDisplayedText.field(path)) resolves to \(MCPDisplayedText.field(existing)), which was not the path reviewed"
    }

    /// `~` in the review is the account home. A serve-time `HOME` that points
    /// somewhere else is a write root the review did not name.
    static func unreviewedHome(_ home: String) -> String? {
        guard let passwd = passwdHome() else {
            return "\(MCPDisplayedText.field(home)) resolves to a directory that was not the path reviewed"
        }
        let resolved = realPath(home)
        if sameReviewedDirectory(resolved, realPath(passwd)) { return nil }
        return "\(MCPDisplayedText.field(home)) resolves to \(MCPDisplayedText.field(resolved)), which was not the path reviewed"
    }

    static func passwdHome() -> String? {
        guard let entry = getpwuid(geteuid()), let dir = entry.pointee.pw_dir else { return nil }
        let home = String(cString: dir)
        return home.isEmpty ? nil : home
    }

    static func unreviewedWrite(paths writable: [String]) -> String? {
        for path in writable {
            let resolved = realPath(path)
            if sameReviewedDirectory(path, resolved) { continue }
            return "\(MCPDisplayedText.field(path)) resolves to \(MCPDisplayedText.field(resolved)), which was not the path reviewed"
        }
        return nil
    }

    /// Same directory, including the `/tmp` → `/private/tmp` alias. A symlink
    /// to a different tree is not the same directory.
    static func sameReviewedDirectory(_ reviewed: String, _ resolved: String) -> Bool {
        if reviewed == resolved { return true }
        return tmpAlias(directorySpelling(reviewed)) == tmpAlias(directorySpelling(resolved))
    }

    /// Directory spellings compared without a trailing slash:
    /// `NSTemporaryDirectory()` keeps one and `realpath` drops it.
    static func directorySpelling(_ path: String) -> String {
        var spelling = path
        while spelling.count > 1, spelling.hasSuffix("/") { spelling.removeLast() }
        return spelling
    }

    static func tmpAlias(_ path: String) -> String {
        if path == "/tmp" { return "/private/tmp" }
        if path.hasPrefix("/tmp/") { return "/private/tmp/" + path.dropFirst("/tmp/".count) }
        // /var is the same firmlink: Foundation spells the per-user temp
        // root /var/folders/... on some systems and /private/var/folders/...
        // on others, and realpath always lands on the latter.
        if path == "/var" { return "/private/var" }
        if path.hasPrefix("/var/") { return "/private/var/" + path.dropFirst("/var/".count) }
        return path
    }

    /// Allow filters add a resolved spelling only when it is the same
    /// directory. Deny filters also add a different real path, so a symlink
    /// at `~/.ssh` or the config directory does not leave the target readable.
    /// A deny also names the openings of a missing name (every directory a
    /// link created there could send the credential to), but only when the
    /// cage could create one: some entry on the credential's path lies
    /// inside `writable`. Everywhere else `(deny file-write*)` and
    /// `(deny file-link)` already refuse that create, a link, a rename or a
    /// clone onto it alike, and the openings would deny `/Users` and the
    /// home for a `~/.config` linked into a dotfiles directory. A path whose
    /// entries cannot be listed keeps them.
    static func paths(_ raw: [String], denyTargets: Bool, writable: [String]) -> String {
        let insideWriteRoot = insideAny(writable)
        // Scalar identity, not String equality. Swift treats NFC and NFD as
        // the same string, and a catalog name in the other form would be dropped.
        var seen = Set<[UInt32]>()
        func fresh(_ text: String) -> Bool {
            seen.insert(text.unicodeScalars.map(\.value)).inserted
        }
        var filters: [String] = []
        for path in raw {
            let resolved = denyTargets ? deniedRealPath(path) : realPath(path)
            var spellings = (denyTargets || sameReviewedDirectory(path, resolved)) ? [path, resolved] : [path]
            if denyTargets {
                var expanded: [String] = []
                var roots = spellings + seatbeltSpellings(resolved)
                let creatable = entriesOnPath(path).map { $0.contains(where: insideWriteRoot) } ?? true
                for opening in creatable ? missingSymlinkOpenings(path) : [] {
                    roots.append(opening)
                    roots.append(contentsOf: seatbeltSpellings(opening))
                }
                for spelling in roots {
                    for form in unicodeForms(spelling) {
                        expanded.append(contentsOf: seatbeltSpellings(form))
                    }
                }
                spellings = expanded
            }
            for spelling in spellings where fresh(spelling) {
                filters.append("(subpath \(seatbeltString(escape(spelling), raw: false)))")
                if denyTargets {
                    let pattern = "(regex \(seatbeltString(seatbeltPathPattern(spelling), raw: true)))"
                    if fresh(pattern) { filters.append(pattern) }
                }
            }
        }
        return filters.joined(separator: " ")
    }

    static func realPath(_ path: String) -> String {
        if let resolved = resolveExisting(path) { return resolved }
        return resolvingMissingSuffix(path)
    }

    static func parentDirectory(_ path: String) -> String {
        guard path != "/" else { return "/" }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 1 else { return "/" }
        return "/" + parts.dropLast().joined(separator: "/")
    }

    /// Collapse `.` and `..` in a suffix onto a directory the walk already
    /// reached. `URL` is not used, so a missing `..` does not grow the path.
    static func lexicalJoin(_ base: String, _ suffix: [String]) -> String {
        let combined = (base == "/" ? "" : base) + "/" + suffix.joined(separator: "/")
        return lexicalAbsolute(combined)
    }

    /// Collapse `.` and `..` without asking `URL` to delete a component.
    /// Used for the not-yet-existing suffix. A symlink component is followed
    /// by the walk before this runs, so `..` is not popped past that link.
    static func lexicalAbsolute(_ path: String) -> String {
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if parts.isEmpty == false { parts.removeLast() }
                continue
            }
            parts.append(String(part))
        }
        return "/" + parts.joined(separator: "/")
    }

    static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// NFC and NFD of one path. A catalog name in the other form misses a
    /// byte-for-byte subpath. ASCII paths are one entry.
    static func unicodeForms(_ path: String) -> [String] {
        var forms: [String] = []
        var seen = Set<[UInt32]>()
        for form in [path, path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping] {
            let scalars = form.unicodeScalars.map(\.value)
            if seen.insert(scalars).inserted { forms.append(form) }
        }
        return forms
    }

    static func resolveExisting(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func escape(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Bytes per string literal. `sandbox-exec` rejects any one literal
    /// longer than 1023 bytes ("Error reading string"), measured on macOS 27,
    /// and a case-folded path regex is ~7 bytes per letter.
    static let seatbeltLiteralBytes = 960

    /// `escaped` as one SBPL string: a literal when it fits, otherwise the
    /// same string built with `string-append`. Chunks end on scalar
    /// boundaries and never between a backslash and the scalar it escapes.
    static func seatbeltString(_ escaped: String, raw: Bool) -> String {
        var chunks: [String] = []
        var current = ""
        var bytes = 0
        var atom = ""
        for scalar in escaped.unicodeScalars {
            atom.unicodeScalars.append(scalar)
            // A backslash and the scalar it escapes are one atom.
            if scalar == "\\", atom.unicodeScalars.count == 1 { continue }
            let size = atom.utf8.count
            if bytes + size > seatbeltLiteralBytes, bytes > 0 {
                chunks.append(current)
                current = ""
                bytes = 0
            }
            current += atom
            bytes += size
            atom = ""
        }
        current += atom
        chunks.append(current)
        let open = raw ? "#\"" : "\""
        let literals = chunks.map { open + $0 + "\"" }
        return literals.count == 1 ? literals[0] : "(string-append " + literals.joined(separator: " ") + ")"
    }

    /// The `MCPLaunchError` for a profile `sandbox-exec` would refuse.
    static func profileFailure(server: String, reason: String) -> MCPLaunchError {
        .sandbox("could not build the sandbox profile for MCP server \(MCPDisplayedText.field(server)): \(reason)")
    }

    #if os(macOS)
    private typealias CompileProfile = @convention(c) (
        UnsafePointer<CChar>, UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    ) -> UnsafeMutableRawPointer?
    private typealias FreeProfile = @convention(c) (UnsafeMutableRawPointer) -> Void

    /// Two C function pointers, set once when libsandbox is loaded and never
    /// changed; `@convention(c)` types are not Sendable only because the
    /// compiler cannot see that. Each call gets its own buffers.
    private struct ProfileCompiler: @unchecked Sendable {
        let compile: CompileProfile
        let free: FreeProfile
    }

    /// libsandbox's compiler, the one `sandbox-exec -p` runs. Nil when the
    /// symbols are missing; launch then reports what sandbox-exec prints.
    private static let profileCompiler: ProfileCompiler? = {
        guard let library = dlopen("/usr/lib/libsandbox.1.dylib", RTLD_NOW),
            let compile = dlsym(library, "sandbox_compile_string"),
            let free = dlsym(library, "sandbox_free_profile")
        else { return nil }
        return ProfileCompiler(
            compile: unsafeBitCast(compile, to: CompileProfile.self), free: unsafeBitCast(free, to: FreeProfile.self))
    }()

    /// The largest profile rv compiles. libsandbox's limit is on filter
    /// count, not bytes: measured on macOS 27 it refuses about 2700 deny
    /// rules (~5400 filters) as "profile too large", cleanly, on both the
    /// compile thread and under `sandbox-exec -p`, and the stack it recurses
    /// on grows with that count. Dense short filters reach the limit at fewer
    /// bytes than long ones, so the byte cap is set for the densest shape: at
    /// 288 KiB such a profile is ~2050 rules with a ~1.9 MiB peak stack — over
    /// 4x inside the 8 MB stack `sandbox-exec -p` recompiles on in the child,
    /// ~8x inside `profileCompileStackBytes` — and compiles in about 0.7 s.
    /// The cap is 312 KiB (~2220 such rules, ~18% under the limit, ~2 MiB of
    /// stack) so a letter-heavy home, ~306 KB on macOS with the judge Core ML
    /// caches and `~/.local/share/opencode` denied (few, long filters, a far
    /// smaller peak), still compiles; an everyday profile is about 24 KB.
    static let maximumProfileBytes = 312 * 1024

    /// The compile's own stack. A 128 KB profile of distinct filters
    /// overflowed a 512 KiB thread (SIGBUS in `expand_logical_conditions`),
    /// the stack `rv mcp serve` and Swift Testing run synchronous code on.
    static let profileCompileStackBytes = 16 << 20

    /// How long a compile may take before the profile is refused. Round 12
    /// measured a profile shape that compiled for over 20 minutes.
    static let profileCompileSeconds = 60

    /// Each compile's answer, by its key, until the caller takes it. A
    /// compile that outlived its caller (and so refused its server) leaves
    /// its one entry behind.
    private static let compileOutcomes = Mutex<[UUID: String?]>([:])

    /// The compiler's first error line for `profile`, or nil when it
    /// compiles. Nothing is applied or launched. It runs on a thread of its
    /// own with `profileCompileStackBytes`, never on the caller's stack, and
    /// a profile over `maximumProfileBytes` or a compile that does not
    /// return in `profileCompileSeconds` is an error.
    static func profileCompileError(_ profile: String) -> String? {
        let size = profile.utf8.count
        if size > maximumProfileBytes {
            return "the profile is \(size) bytes, more than the \(maximumProfileBytes) rv compiles"
        }
        guard let compiler = profileCompiler else { return nil }
        let key = UUID()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            let error = compile(profile, with: compiler)
            compileOutcomes.withLock { _ = $0.updateValue(error, forKey: key) }
            done.signal()
        }
        thread.stackSize = profileCompileStackBytes
        thread.start()
        guard done.wait(timeout: .now() + .seconds(profileCompileSeconds)) == .success,
            let error = compileOutcomes.withLock({ $0.removeValue(forKey: key) })
        else { return "the profile did not compile within \(profileCompileSeconds) seconds" }
        return error
    }

    private static func compile(_ profile: String, with compiler: ProfileCompiler) -> String? {
        var error: UnsafeMutablePointer<CChar>?
        if let compiled = profile.withCString({ compiler.compile($0, nil, &error) }) {
            compiler.free(compiled)
            return nil
        }
        guard let error else { return "the profile did not compile" }
        defer { Darwin.free(error) }
        let text = String(cString: error)
        let line = text.split(separator: "\n").first.map(String.init) ?? ""
        return line.isEmpty ? "the profile did not compile" : MCPDisplayedText.field(line)
    }
    #endif
}
