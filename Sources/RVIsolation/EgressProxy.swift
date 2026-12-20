#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import RVDomain
import RVFileStore
import RVPolicy
import Synchronization

/// Why one CONNECT was denied. Raw values are the `egress-denials.jsonl`
/// spellings: existing values are preserved, and the old catch-all
/// `dial-failed` now covers only connect failures (DNS and filter
/// refusals record precisely). `denied-credential` covers only credentialed
/// mode: a missing, malformed, or unknown proxy credential.
public enum EgressDenialReason: String, Sendable, Equatable, CaseIterable {
    case headerTooLarge = "header-too-large"
    case deniedPolicy = "denied-policy"
    case deniedCredential = "denied-credential"
    case malformed = "malformed"
    case dnsFailed = "dns-failed"
    case addressFiltered = "address-filtered"
    case dialFailed = "dial-failed"
    /// Binary-scoped policy: the bound runtime binary is not admitted or
    /// its admission-time pin no longer matches (hash changed, unreadable,
    /// never pinned, or the pin cache refused a new entry). Fail closed.
    case binaryMismatch = "binary-mismatch"
    /// Binary-scoped policy on an unattributed proxy instance: no runtime
    /// binding, so no peer can be attributed. Fail closed.
    case unattributedPeer = "unattributed-peer"
    /// The TLS ClientHello named a different server than the CONNECT
    /// authority (or was not TLS with an SNI at all) on a credentialed
    /// proxy, which binds each tunnel to the origin it dials.
    case sniMismatch = "sni-mismatch"
    /// Today's budget is spent (`rv budget`): a new tunnel to a model API
    /// is refused until midnight or until the owner raises the line.
    case budgetSpent = "budget-spent"
}

/// Review-queue intake for one `denied-policy` refusal. The hook calls
/// `answer` once, from any thread, with the id of the proposal now awaiting a
/// human for that denial (nil when none). The proxy calls it from its own
/// dispatch queue. Only an advertising instance (`advertisesProposals`)
/// waits on `answer`, at most `proposalWait`; every other instance,
/// including every production proxy today, files and denies without
/// waiting. A hook that hops into Swift concurrency (the supervisor's does,
/// to reach the review-queue actor) can therefore delay only the id, never
/// the deny.
///
/// The hook must not block: it runs on one process-wide serial queue, so a
/// blocking hook delays every proxy's later hooks.
public typealias EgressReviewHook = @Sendable (
    _ denial: EgressProxyDenial, _ answer: @escaping @Sendable (String?) -> Void
) -> Void

/// Unguessable token binding one proxy client to its grant.
///
/// The supervisor mints one credential per runtime (or per approval), maps it
/// to that principal's `EgressGrant`, and delivers the token to that runtime
/// alone over its private channel. Every request through a credentialed proxy
/// must present a mapped token; a sibling runtime holds a different token and
/// is judged against its own grant, so it cannot ride another grant's rights.
/// Equality is constant-time over equal lengths. The token is never written
/// to the denial log.
public struct EgressProxyCredential: Hashable, Sendable {
    public var rawValue: String

    /// Mints a fresh 256-bit token, lowercase hex.
    public init() {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) }
        self.rawValue = bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Names a credential the supervisor already minted, for distribution and
    /// tests. Naming a token grants nothing by itself; the proxy maps it to
    /// a grant only when the supervisor configured that mapping.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static func == (left: Self, right: Self) -> Bool {
        let a = Array(left.rawValue.utf8)
        let b = Array(right.rawValue.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) {
            diff |= x ^ y
        }
        return diff == 0
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(rawValue)
    }
}

/// One denied CONNECT, recorded for the allowlist learning loop.
public struct EgressProxyDenial: Sendable, Equatable {
    public var host: String
    public var port: Int
    public var reason: EgressDenialReason
    public var recordedAt: Date
    /// Observed runtime binary for binary-scope denials; nil otherwise.
    public var binaryPath: String?

    public init(
        host: String,
        port: Int,
        reason: EgressDenialReason,
        recordedAt: Date,
        binaryPath: String? = nil
    ) {
        self.host = host
        self.port = port
        self.reason = reason
        self.recordedAt = recordedAt
        self.binaryPath = binaryPath
    }
}

/// Why the egress proxy could not bind. Carries the phase plus the errno
/// (or EAI code) observed there. Callers fail closed; the value exists for
/// diagnostics and tests.
public enum EgressStartError: Error, Sendable, Equatable {
    /// `getaddrinfo("127.0.0.1", "0")` failed; the code is the EAI result.
    case resolveLoopbackFailed(code: Int32)
    case socketFailed(errno: Int32)
    case bindFailed(errno: Int32)
    case listenFailed(errno: Int32)
    case addressFailed(errno: Int32)
}

/// One dial attempt's outcome. The proxy denies the CONNECT either way;
/// the cases exist so tests pin the filter and callers can tell DNS
/// failure from policy filtering from refused connections.
enum DialOutcome: Sendable, Equatable {
    case connected(Int32)
    /// No address resolved: lookup failure, empty answer, or a lookup
    /// that outlived `resolveTimeout` or the resolver budget.
    case dnsFailed
    /// Any resolved address failed the public-unicast filter (external
    /// verdict is consensus over the whole answer set: a mixed answer is
    /// refused without dialing, like the admission GET door).
    case addressFiltered
    /// Every resolved address passed the filter but socket or connect
    /// failed on all of them.
    case connectFailed
}

/// One resolved dial candidate: a copied sockaddr plus the socket parameters
/// `dial` needs. Internal so tests pin the admission verdict with synthetic
/// addresses instead of live DNS.
struct EgressDialCandidate: Sendable {
    var family: Int32
    var socktype: Int32
    var proto: Int32
    var address: sockaddr_storage
    var length: socklen_t
}

/// HTTP CONNECT proxy for contained agent runtimes.
///
/// Binds 127.0.0.1 on an ephemeral port; the cage reaches it through the
/// seatbelt `localhost` rule and can dial nothing else directly. Each
/// CONNECT is admitted by policy (generic public web hosts in Standard
/// mode, or loopback targets on any port) and resolved here, host-side:
/// clients never supply IPs. Resolution happens once per admission, bounded
/// by `resolveTimeout`, and the proxy dials exactly the filtered sockaddr
/// it resolved, so there is no check-to-use race and no pin cache a
/// poisoned first answer can persist in; external names whose answer set
/// is not entirely public-unicast are refused without dialing. Denials are
/// logged; allowed streams relay as opaque bytes. One proxy per runtime
/// (REQ-2-1); `stop` ends new accepts and lets in-flight relays drain.
///
/// Binary scope (per-runtime attribution): TCP loopback carries no peer
/// credentials, so there is deliberately no per-connection PID lookup —
/// attribution is the instance. A proxy bound to one runtime's admitted
/// binary enforces `EgressBinaryPolicy` plus the endpoint policy on every
/// request (OpenShell `endpoint_allowed + binary_allowed`); an unbound
/// instance under a binary-scoped policy fails closed.
///
/// Scope. The shared-loopback interface has no per-workspace isolation, so
/// the open mode below (`init(policy:)`) serves any local process that can
/// reach the port: it is host-loopback-reachable, not a workspace or runtime
/// boundary, and one open instance cannot give co-tenants different rights.
/// Workspace/runtime scoping requires credentialed mode (`init(grants:)`):
/// every request must present a supervisor-mapped credential and is judged
/// against that principal's grant only.
///
/// Residual. The relay is opaque bytes: the proxy cannot verify the origin's
/// TLS identity, so a resolver that controls every answer for a name can
/// still steer one connection to its own address. The backstop is end-to-end
/// TLS verification by the client, which a poisoned address cannot forge.
/// A client that skips hostname verification is exposed by its own choice.
public final class EgressProxy: @unchecked Sendable {
    /// Shared policy for open mode. Nil grants means open mode; non-nil
    /// (even empty, which denies everything) means credentialed mode.
    private let policy: EgressHostPolicy
    private let binaryPolicy: EgressBinaryPolicy
    private let attribution: EgressRuntimeAttribution?
    private let pins: EgressBinaryPinCache
    private let grants: [EgressProxyCredential: EgressGrant]?
    private let record: @Sendable (EgressProxyDenial) -> Void
    /// Review-queue intake for `denied-policy` refusals. On an instance
    /// whose approvals take effect live (`advertisesProposals`) the answered
    /// id is awaited at most `proposalWait` and named in the refusal body;
    /// past that the deny goes out without one.
    private let review: EgressReviewHook?
    /// Owner-set audit mode for this instance's allowlist; nil enforces.
    private let audit: EgressAuditMode?
    /// One `egress.allowed` row per external host this runtime dialed; nil records none.
    private let allowed: EgressAllowedAudit?
    /// Bound on waiting for `review`. A stuck queue costs each policy deny
    /// this much latency, never a hang and never an allow. Injectable for
    /// tests on starved CI hosts.
    let proposalWait: TimeInterval
    static let defaultProposalWait: TimeInterval = 0.25
    /// Runs review hooks off the serve thread, one at a time. Serial so a
    /// hook that blocks parks one thread, not a growing set drawn from the
    /// root pool the relay queue also uses; the cost is that it delays
    /// later hooks' answers too (each serve thread still gives up after
    /// `proposalWait`, so the deny is never held longer than that).
    private static let reviewDispatch = DispatchQueue(
        label: "rv.egress.review", qos: .userInitiated
    )
    /// At most this many serve threads wait on `review` at once; a flood of
    /// fresh denied hosts past it still files proposals but denies at once,
    /// so it cannot park the relay queue's threads. Per instance and
    /// injectable for tests (small CI hosts run the cap test at 1).
    let maximumProposalWaiters: Int
    static let defaultMaximumProposalWaiters = 4
    private let proposalWaiters = Mutex(0)
    /// The project's upload meter (plan piece 4.5): bytes relayed toward an
    /// external host rv hasn't seen are counted, and past 256 KB the write
    /// waits on the project's one ask for that host. Nil counts nothing.
    private let upload: ProjectUploadMeter?
    /// Who this runtime's upload asks go to; bound once the runtime's
    /// admission channel exists (after spawn, before resume).
    private let uploadApprover = Mutex<SecretRequestApprover?>(nil)
    /// Resolves one admitted target to the candidate set `dial` checks and
    /// connects. Production is `boundedResolver(budget: resolverBudget)`;
    /// tests inject answers.
    let resolve: @Sendable (String, Int) -> [EgressDialCandidate]
    /// Connects one vetted candidate, or nil. Production is
    /// `connectCandidate`; tests observe which address was dialed.
    let connector: @Sendable (EgressDialCandidate) -> Int32?
    /// This instance's outstanding-lookup budget. Per proxy (one per
    /// runtime) so one runtime's hung lookups cannot starve another's;
    /// only `EgressResolverBudget.processCeiling` is shared.
    let resolverBudget: EgressResolverBudget
    let lock = NSLock()
    /// Phase 4 live supplement: human-approved exact host/port rules loaded
    /// without restart. Additive to the startup policy; every admission
    /// still dials through the public-unicast filter, so a supplement
    /// cannot open loopback, LAN, or metadata endpoints.
    private var supplementRules: Set<LiveNetworkRule> = []
    private var supplementGeneration: UInt64 = 0
    private var listenFD: Int32 = -1
    private var running = false
    private let acceptQueue = DispatchQueue(label: "rv.egress.accept", qos: .userInitiated)
    /// `refuseModelCalls(when:)`: today's budget check, or nil.
    private let modelCallsRefused = Mutex<(@Sendable () -> Bool)?>(nil)
    private let relayQueue = DispatchQueue(
        label: "rv.egress.relay", qos: .userInitiated, attributes: .concurrent
    )

    /// Open mode: any local connector is judged against `policy`. This mode
    /// cannot scope rights per runtime or per workspace; prefer
    /// `init(grants:)` wherever co-tenants must not share rights.
    public convenience init(
        policy: EgressHostPolicy = .publicHTTPS,
        binaryPolicy: EgressBinaryPolicy = EgressBinaryPolicy(),
        attribution: EgressRuntimeAttribution? = nil,
        pins: EgressBinaryPinCache = EgressBinaryPinCache(),
        record: (@Sendable (EgressProxyDenial) -> Void)? = nil
    ) {
        self.init(
            policy: policy, grants: nil, binaryPolicy: binaryPolicy, attribution: attribution,
            pins: pins, record: record
        )
    }

    /// Credentialed mode: each request must present a mapped credential and
    /// is judged against that principal's grant only. Missing, malformed, or
    /// unknown credentials are denied with 407 (`denied-credential`) before
    /// policy runs, so an unauthenticated sibling cannot ride any grant.
    /// Binary scope composes: when `binaryPolicy` is scoped, the instance
    /// attribution gate runs before credential authentication in both modes.
    /// `review` is the review-queue intake for `denied-policy` refusals. A
    /// credentialed instance never names the proposal id in the refusal body
    /// (`advertisesProposals` is false: live rules do not reach it), so here
    /// the hook only files the proposal.
    public convenience init(
        grants: [EgressProxyCredential: EgressGrant],
        binaryPolicy: EgressBinaryPolicy = EgressBinaryPolicy(),
        attribution: EgressRuntimeAttribution? = nil,
        pins: EgressBinaryPinCache = EgressBinaryPinCache(),
        record: (@Sendable (EgressProxyDenial) -> Void)? = nil,
        review: EgressReviewHook? = nil
    ) {
        self.init(
            policy: .publicHTTPS, grants: grants, binaryPolicy: binaryPolicy, attribution: attribution,
            pins: pins, record: record, review: review
        )
    }

    /// Credentialed mode feeding the project's upload meter (plan piece 4.5)
    /// and, when given, the first-allowed-call-per-site audit rows.
    convenience init(
        grants: [EgressProxyCredential: EgressGrant], record: (@Sendable (EgressProxyDenial) -> Void)?,
        review: EgressReviewHook?, upload: ProjectUploadMeter, allowed: EgressAllowedAudit? = nil
    ) {
        self.init(
            policy: .publicHTTPS, grants: grants, record: record, review: review, upload: upload, allowed: allowed)
    }

    /// Designated initializer behind both modes. `grants == nil` is open
    /// mode. Module-internal so tests can inject the resolver or budget;
    /// a nil `resolve` is production `getaddrinfo` under this instance's
    /// own budget.
    init(
        policy: EgressHostPolicy,
        grants: [EgressProxyCredential: EgressGrant]?,
        binaryPolicy: EgressBinaryPolicy = EgressBinaryPolicy(),
        attribution: EgressRuntimeAttribution? = nil,
        pins: EgressBinaryPinCache = EgressBinaryPinCache(),
        record: (@Sendable (EgressProxyDenial) -> Void)?,
        review: EgressReviewHook? = nil,
        audit: EgressAuditMode? = nil,
        upload: ProjectUploadMeter? = nil,
        allowed: EgressAllowedAudit? = nil,
        proposalWait: TimeInterval = EgressProxy.defaultProposalWait,
        maximumProposalWaiters: Int = EgressProxy.defaultMaximumProposalWaiters,
        resolverBudget: EgressResolverBudget = EgressResolverBudget(
            limit: EgressResolverBudget.perProxyLimit, parent: .processCeiling
        ),
        resolve: (@Sendable (String, Int) -> [EgressDialCandidate])? = nil,
        connect: (@Sendable (EgressDialCandidate) -> Int32?)? = nil
    ) {
        self.policy = policy
        self.binaryPolicy = binaryPolicy
        self.attribution = attribution
        self.pins = pins
        self.grants = grants
        self.record = record ?? EgressProxy.productionDenialLog()
        self.review = review
        self.audit = audit
        self.upload = upload
        self.allowed = allowed
        self.proposalWait = proposalWait
        self.maximumProposalWaiters = maximumProposalWaiters
        self.resolverBudget = resolverBudget
        self.resolve = resolve ?? EgressProxy.boundedResolver(budget: resolverBudget)
        self.connector = connect ?? EgressProxy.connectCandidate
        admitAttributionPin()
    }

    /// While `spent` says so, new tunnels to model APIs are refused
    /// (`budget-spent`). Set once, when the box's proxy starts.
    public func refuseModelCalls(when spent: @escaping @Sendable () -> Bool) {
        modelCallsRefused.withLock { $0 = spent }
    }

    /// Single-credential spelling for the per-server MCP sandbox proxy:
    /// one principal, judged against `policy`. A nil credential is open
    /// mode. Clients present the token as the proxy URL's userinfo
    /// (`http://<token>@127.0.0.1:<port>`), the same convention the grants
    /// mode parses. `audit` puts the allowlist in audit mode.
    public convenience init(
        policy: EgressHostPolicy = .publicHTTPS,
        record: (@Sendable (EgressProxyDenial) -> Void)? = nil,
        clientCredential: String?,
        audit: EgressAuditMode? = nil
    ) {
        guard let clientCredential else {
            self.init(policy: policy, grants: nil, record: record, audit: audit)
            return
        }
        self.init(
            policy: .publicHTTPS,
            grants: [
                EgressProxyCredential(rawValue: clientCredential): EgressGrant(
                    principal: EgressPrincipal(rawValue: "rv:single-credential"),
                    policy: policy
                )
            ],
            record: record,
            audit: audit
        )
    }

    /// Binds the admission channel this runtime's upload asks go through.
    func bindUploadApprover(_ approver: SecretRequestApprover) {
        uploadApprover.withLock { $0 = approver }
    }

    /// The upload check for bytes relayed toward `host`, or nil when this
    /// instance meters nothing there (no meter, or a loopback target).
    private func uploadCheck(host: String, external: Bool) -> (@Sendable (Int) -> Bool)? {
        guard let upload, external else { return nil }
        return { [weak self] bytes in
            upload.admit(host: host, bytes: bytes, approver: self?.uploadApprover.withLock { $0 })
        }
    }

    /// Whether this instance audits its allowlist instead of enforcing it.
    public var auditsAllowlist: Bool { audit != nil }

    /// Bound port after `start` succeeds.
    public var port: Int {
        lock.lock()
        defer { lock.unlock() }
        return boundPort
    }
    var requestedPort = 0  // what `start` binds (0: any); `start(preferring:)` sets it under `lock`
    private var boundPort: Int = 0

    /// Generation the proxy currently enforces (0 until the first push).
    public var currentSupplementGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return supplementGeneration
    }

    /// Whether live supplement rules are enforced by this instance.
    /// Credentialed instances judge every request against the presenting
    /// grant alone (see `supplementAdmits`), so a supplement push loads
    /// but never admits there; supervisors must not record it as loaded.
    public var enforcesSupplement: Bool { grants == nil }

    /// Load a live rule set. Applies only when `generation` is newer than
    /// the enforced one (OpenShell generation guard): stale or reordered
    /// pushes are ignored, so enforcement only ever moves forward.
    /// Returns the enforced generation after the call.
    @discardableResult
    public func updateSupplement(
        _ rules: Set<LiveNetworkRule>,
        generation: UInt64
    ) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        if generation > supplementGeneration {
            supplementRules = rules
            supplementGeneration = generation
        }
        return supplementGeneration
    }

    /// Bind 127.0.0.1:0, listen, and serve until `stop`. Returns the bound
    /// port, or the phase plus errno when the socket cannot be established
    /// (fail closed: without a proxy the cage has no route out at all).
    /// Starting a running proxy returns the bound port again.
    public func start() -> Result<Int, EgressStartError> {
        // The lock is held through bind/listen (numeric loopback only, so
        // no resolver wait): start and stop are atomic against each other,
        // concurrent starts cannot leak a listen fd or double the accept
        // loop, and a stop during the bind window cannot be undone when
        // start publishes `running`.
        lock.lock()
        defer { lock.unlock() }
        if running {
            return .success(boundPort)
        }
        var hints = addrinfo()
        memset(&hints, 0, MemoryLayout<addrinfo>.size)
        hints.ai_family = AF_INET
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        var info: UnsafeMutablePointer<addrinfo>?
        let gai = getaddrinfo("127.0.0.1", String(requestedPort), &hints, &info)
        guard gai == 0, let first = info else {
            return .failure(.resolveLoopbackFailed(code: gai))
        }
        defer { freeaddrinfo(first) }
        let fd = socket(first.pointee.ai_family, first.pointee.ai_socktype | egressSocketCloexec, first.pointee.ai_protocol)
        guard fd >= 0 else { return .failure(.socketFailed(errno: errno)) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        guard bind(fd, first.pointee.ai_addr, first.pointee.ai_addrlen) == 0 else {
            let code = errno
            close(fd)
            return .failure(.bindFailed(errno: code))
        }
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            return .failure(.listenFailed(errno: code))
        }
        var name = sockaddr_storage()
        var nameLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var savedErrno: Int32 = 0
        let bound: Int = withUnsafeMutablePointer(to: &name) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                guard getsockname(fd, address, &nameLength) == 0 else {
                    savedErrno = errno
                    return 0
                }
                return Int(EgressProxy.port(of: address))
            }
        }
        guard bound > 0 else {
            close(fd)
            return .failure(.addressFailed(errno: savedErrno))
        }
        listenFD = fd
        boundPort = bound
        running = true
        acceptQueue.async { [weak self] in self?.acceptLoop(listen: fd) }
        return .success(bound)
    }

    public func stop() {
        lock.lock()
        running = false
        let fd = listenFD
        listenFD = -1
        boundPort = 0
        lock.unlock()
        // shutdown() first: close() alone does not wake the thread blocked
        // in accept() on Darwin, which would park it (and the listening
        // socket) for the life of the process.
        if fd >= 0 {
            shutdown(fd, Int32(SHUT_RDWR))
            close(fd)
        }
    }

    deinit {
        stop()
    }

    private func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    /// Serves exactly the listen fd `start` bound. The fd is passed by
    /// value and never re-read from shared state: re-reading after a
    /// concurrent `stop()` closed the number could accept on a reused fd
    /// belonging to a sibling runtime's listener and serve that client
    /// under this proxy's grant. Ownership: `stop()` owns closing
    /// `listen`; this loop owns every accepted fd until `serve` takes it.
    private func acceptLoop(listen: Int32) {
        while isRunning() {
            var peer = sockaddr_storage()
            var peerLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            var acceptError: Int32 = 0
            let fd: Int32 = withUnsafeMutablePointer(to: &peer) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    let accepted = egressAccept(listen, address, &peerLength)
                    if accepted < 0 { acceptError = errno }
                    return accepted
                }
            }
            // stop() may have run while blocked in accept (its shutdown
            // wakes us). If the fd number was already reused, a successful
            // accept may hold a sibling's client: close it unserved.
            lock.lock()
            let stillMine = running && listenFD == listen
            lock.unlock()
            guard stillMine else {
                if fd >= 0 { close(fd) }
                return
            }
            guard fd >= 0 else {
                // Accept failures are abnormal; surface the errno instead
                // of spinning silently (under load these would otherwise
                // surface only as client-side timeouts).
                Self.complain("rv.egress: accept failed errno=\(acceptError)")
                usleep(50_000)
                continue
            }
            relayQueue.async { [weak self] in
                guard let self else {
                    close(fd)
                    return
                }
                self.serve(client: fd)
            }
        }
    }

    private func serve(client: Int32) {
        EgressProxy.suppressSIGPIPE(client)
        EgressProxy.setTimeout(client, seconds: 10)
        switch EgressProxy.readHeaders(client, maximumBytes: 65_536) {
        case .failure:
            close(client)
            return
        case .oversized:
            deny(client: client, host: "", port: 0, reason: .headerTooLarge)
            return
        case .success(let header, let leftover):
            serveRequest(client: client, header: header, leftover: leftover)
        }
    }

    /// Shell around the pure admission ladder: parse, gather the effectful
    /// inputs as values, decide, then execute the verdict.
    private func serveRequest(client: Int32, header: String, leftover: [UInt8]) {
        let shape: EgressRequestShape
        let target: EgressTarget
        if let parsed = EgressWire.parseCONNECT(header: header) {
            shape = .connect
            target = EgressTarget(host: parsed.host, port: parsed.port)
        } else if let parsed = EgressWire.parseAbsoluteHTTP(header: header) {
            // Absolute-URI is the plaintext shape: loopback gateways and
            // servers (the cage reaches loopback directly, so relaying grants
            // no new capability) plus public port-80 traffic under the same
            // policy and public-unicast dial filter as CONNECT. Tunneling
            // plaintext grants no capability that tunneling TLS does not.
            shape = .absoluteHTTP
            target = EgressTarget(host: parsed.host, port: parsed.port)
        } else {
            deny(client: client, host: "", port: 0, reason: .malformed)
            return
        }
        let credential = admissionCredential(header: header)
        // Authenticate before the binary gate: an unauthenticated caller
        // must not trigger per-request rehashing (up to the 256 MiB bound
        // on the mismatch path) or learn binary state from a 403-vs-407
        // distinction. The gate is only evaluated for authenticated callers.
        let binaryGateDenial: EgressBinaryGateDenial?
        if case .rejected = credential {
            binaryGateDenial = nil
        } else {
            binaryGateDenial = binaryGate()
        }
        let verdict = EgressAdmission.decide(
            target: target,
            shape: shape,
            credential: credential,
            binaryGateDenial: binaryGateDenial,
            supplementAllows: supplementAdmits(host: target.host, port: target.port),
            auditsAllowlist: audit != nil
        )
        // At today's budget line, a new model call is refused; a refusal
        // the ladder already made stays as it was.
        if verdict.refuses == false, SpendLine.isModelHost(target.host), modelCallsRefused.withLock({ $0 })?() == true {
            deny(client: client, host: target.host, port: target.port, reason: .budgetSpent)
            return
        }
        execute(verdict, client: client, header: header, target: target, leftover: leftover)
    }

    private func execute(
        _ verdict: EgressAdmissionVerdict, client: Int32, header: String, target: EgressTarget, leftover: [UInt8]
    ) {
        switch verdict {
        case .deny(.deniedCredential, _):
            denyProxyAuthRequired(client: client, host: target.host, port: target.port)
        case .deny(let reason, let binaryPath):
            deny(client: client, host: target.host, port: target.port, reason: reason, binaryPath: binaryPath)
        case .tunnel(let external, let requireSNI, let allowedIPs):
            tunnel(
                client: client, target: target, leftover: leftover, external: external, requireSNI: requireSNI,
                allowedIPs: allowedIPs
            )
        case .forward(let external, let allowedIPs):
            forward(
                client: client, header: header, target: target, leftover: leftover, external: external,
                allowedIPs: allowedIPs
            )
        // An audit pass is an unlisted host: it dials public unicast only and
        // never takes owner-set private ranges, whatever the verdict carries.
        case .audited(.tunnel(let external, let requireSNI, _)):
            tunnel(
                client: client, target: target, leftover: leftover, external: external, requireSNI: requireSNI,
                allowedIPs: nil, audited: true)
        case .audited(.forward(let external, _)):
            forward(
                client: client, header: header, target: target, leftover: leftover, external: external,
                allowedIPs: nil, audited: true)
        case .audited:
            // The ladder never nests or audits a deny; anything else refuses.
            deny(client: client, host: target.host, port: target.port, reason: .deniedPolicy)
        }
    }

    /// Writes an audit pass's would-be block after every other check and
    /// before the dial, so no byte goes upstream unlogged. False when it is
    /// not durable (or this instance has no audit mode): the caller refuses.
    private func recordAuditPass(_ target: EgressTarget) -> Bool {
        guard let audit else { return false }
        return audit.record(
            EgressProxyDenial(host: target.host, port: target.port, reason: .deniedPolicy, recordedAt: Date()))
    }

    /// Executes an admitted CONNECT.
    /// `audited`: an audit pass, recorded once SNI checked out (a bare
    /// CONNECT never mints one) and before dialing.
    private func tunnel(
        client: Int32, target: EgressTarget, leftover: [UInt8], external: Bool, requireSNI: Bool,
        allowedIPs: EgressAllowedIPs?, audited: Bool = false
    ) {
        // A `requireSNI` tunnel (credentialed allowlist, external, TLS port)
        // is bound to the origin it dials: the ClientHello's SNI must be
        // that host, so a co-hosted tenant on the same address is not
        // reachable through it. The 200 goes first (clients wait for it
        // before starting TLS), then the first record is read and checked
        // before dialing.
        var hello = leftover
        var established = false
        if requireSNI {
            guard EgressProxy.writeAll(client, bytes: Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8)) else {
                close(client)
                return
            }
            established = true
            guard let first = EgressProxy.readClientHello(client: client, initial: leftover),
                EgressAdmission.checkSNI(expectedHost: target.host, serverName: EgressWire.tlsServerName(first)) == nil
            else {
                close(client)
                record(EgressProxyDenial(host: target.host, port: target.port, reason: .sniMismatch, recordedAt: Date()))
                return
            }
            hello = first
        }
        if audited, recordAuditPass(target) == false {
            if established {
                // The 200 is out, so no refusal body: close and record.
                close(client)
                record(EgressProxyDenial(host: target.host, port: target.port, reason: .deniedPolicy, recordedAt: Date()))
            } else {
                deny(client: client, host: target.host, port: target.port, reason: .deniedPolicy)
            }
            return
        }
        guard
            let upstream = dialUpstream(
                host: target.host, port: target.port, external: external, allowedIPs: allowedIPs, client: client,
                established: established)
        else { return }
        EgressProxy.suppressSIGPIPE(upstream)
        // An audit pass has its own `egress.observed` row; loopback is no site.
        if external, audited == false { allowed?.note(host: target.host, port: target.port) }
        let outbound = uploadCheck(host: target.host, external: external)
        guard (established || EgressProxy.writeAll(client, bytes: Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8))),
            hello.isEmpty || ((outbound?(hello.count) ?? true) && EgressProxy.writeAll(upstream, bytes: hello))
        else {
            close(client)
            close(upstream)
            return
        }
        EgressProxy.setTimeout(client, seconds: 0)
        EgressProxy.setTimeout(upstream, seconds: 0)
        relay(client: client, upstream: upstream, outbound: outbound)
    }

    /// Executes an admitted absolute-URI request.
    private func forward(
        client: Int32, header: String, target: EgressTarget, leftover: [UInt8], external: Bool,
        allowedIPs: EgressAllowedIPs?, audited: Bool = false
    ) {
        if audited, recordAuditPass(target) == false {
            deny(client: client, host: target.host, port: target.port, reason: .deniedPolicy)
            return
        }
        guard
            let upstream = dialUpstream(
                host: target.host, port: target.port, external: external, allowedIPs: allowedIPs, client: client)
        else { return }
        EgressProxy.suppressSIGPIPE(upstream)
        if external, audited == false { allowed?.note(host: target.host, port: target.port) }
        // Origin servers accept absolute-URI (RFC 7230 5.3.2): forward the
        // request with hop-by-hop proxy credentials consumed (LEAK-1: the
        // authenticated Proxy-Authorization field must not travel upstream),
        // then relay both directions.
        let forwarded = Array(EgressProxy.stripProxyAuthorization(header: header).utf8) + leftover
        let outbound = uploadCheck(host: target.host, external: external)
        guard outbound?(forwarded.count) ?? true, EgressProxy.writeAll(upstream, bytes: forwarded) else {
            close(client)
            close(upstream)
            return
        }
        EgressProxy.setTimeout(client, seconds: 0)
        EgressProxy.setTimeout(upstream, seconds: 0)
        relay(client: client, upstream: upstream, outbound: outbound)
    }

    /// Establish the golden pin at bind time: construction of a bound
    /// instance is the admission moment for a per-runtime proxy, so the
    /// bytes measured here — not first-CONNECT bytes — are the trusted
    /// ones (OpenShell trust fixed at creation:
    /// https://docs.nvidia.com/openshell/latest/how-it-works/policies/manage-policies).
    /// Admits exactly when the gate below would consult the pin (scoped +
    /// attributed + policy match), so unbound instances and policy
    /// mismatches never `stat`/hash. A failed admission pins nothing and
    /// every request then denies fail-closed via `verifyAdmitted`.
    private func admitAttributionPin() {
        guard binaryPolicy.isBinaryScoped else { return }
        guard let attribution else { return }
        guard binaryPolicy.match(forBinaryPath: attribution.binaryPath) != nil else { return }
        _ = pins.admit(canonicalPath: attribution.binaryPath)
    }

    /// Binary-scope verdict for one parsed request. Nil admits to the
    /// endpoint policy. Runs per request (not once at bind) so a binary
    /// swapped mid-runtime denies from the next CONNECT on; the pin
    /// cache makes the steady-state cost one `stat` per request.
    /// Verifies against the admission-time pin only: unknown paths deny
    /// without pinning, so a first sighting never both creates the golden
    /// and admits the creating request (OpenShell `verify_or_cache`
    /// compare/update shape:
    /// https://raw.githubusercontent.com/NVIDIA/OpenShell/f88aecfd92e02cb1b5388041f09930d78065979a/crates/navigator-sandbox/src/identity.rs).
    private func binaryGate() -> EgressBinaryGateDenial? {
        guard binaryPolicy.isBinaryScoped else { return nil }
        guard let attribution else {
            return EgressBinaryGateDenial(reason: .unattributedPeer, binaryPath: nil)
        }
        guard binaryPolicy.match(forBinaryPath: attribution.binaryPath) != nil else {
            return EgressBinaryGateDenial(reason: .binaryMismatch, binaryPath: attribution.binaryPath)
        }
        switch pins.verifyAdmitted(canonicalPath: attribution.binaryPath) {
        case .pinned, .match:
            return nil
        case .mismatch, .unreadable:
            return EgressBinaryGateDenial(reason: .binaryMismatch, binaryPath: attribution.binaryPath)
        }
    }

    /// Exact live-rule match on canonical host plus port. Supplement rules
    /// are DNS-only by construction and always dial the filtered external
    /// path, so this admits no loopback, LAN, or metadata target.
    /// Open mode only: supplement rules are instance-wide, so honoring them
    /// in credentialed mode would let one principal ride a rule approved for
    /// another. Credentialed requests are judged against their grant alone.
    private func supplementAdmits(host: String, port: Int) -> Bool {
        guard grants == nil else { return false }
        guard let rule = LiveNetworkRule(host: host, port: port) else {
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        return supplementRules.contains(rule)
    }

    /// Writes the 403 refusal (`EgressDenialResponse`: status, Proxy-Status,
    /// JSON body), records, then closes. Recording before the FIN means a
    /// client that has read to EOF can rely on the denial being logged; the
    /// full refusal is already written either way. Only a `denied-policy`
    /// denial asks the review queue for a proposal id, bounded by
    /// `proposalWait`.
    private func deny(
        client: Int32,
        host: String,
        port: Int,
        reason: EgressDenialReason,
        binaryPath: String? = nil
    ) {
        let denial = EgressProxyDenial(
            host: host,
            port: port,
            reason: reason,
            recordedAt: Date(),
            binaryPath: binaryPath
        )
        let proposalID = reason == .deniedPolicy ? awaitProposal(for: denial) : nil
        let response = EgressDenialResponse(reason: reason, host: host, port: port, proposalID: proposalID)
        _ = EgressProxy.writeAll(client, bytes: response.bytes)
        record(denial)
        EgressProxy.closeAfterRefusal(client)
    }

    /// Whether refusals on this instance may name a proposal id. Only when
    /// approving it changes this instance's verdict (`enforcesSupplement`:
    /// credentialed instances ignore live rules, so an id there would point
    /// at an approval that never takes effect) and the instance is not
    /// binary-scoped (a binary-gate denial never mints a proposal, so an id
    /// on policy denials would tell the cage its binary passed). Instance
    /// configuration only, never per-request state.
    var advertisesProposals: Bool {
        enforcesSupplement && binaryPolicy.isBinaryScoped == false
    }

    /// The review hook's proposal id, or nil when there is no hook or it
    /// does not answer within `proposalWait`. The intake keeps running past
    /// the deadline; only the id is abandoned.
    ///
    /// Intake without waiting (nil id) when the instance does not
    /// `advertisesProposals`, or when `maximumProposalWaiters` are already
    /// waiting.
    private func awaitProposal(for denial: EgressProxyDenial) -> String? {
        guard let review else { return nil }
        let admitted = advertisesProposals
            && proposalWaiters.withLock { count in
                guard count < maximumProposalWaiters else { return false }
                count += 1
                return true
            }
        guard admitted else {
            Self.reviewDispatch.async { review(denial) { _ in } }
            return nil
        }
        defer { proposalWaiters.withLock { $0 -= 1 } }
        return Self.boundedProposal(for: denial, review: review, wait: proposalWait)
    }

    static func boundedProposal(
        for denial: EgressProxyDenial,
        review: @escaping EgressReviewHook,
        wait: TimeInterval
    ) -> String? {
        let slot = ProposalAnswer()
        reviewDispatch.async {
            review(denial) { slot.fill($0) }
        }
        return slot.take(waiting: wait)
    }

    /// Ends a refused connection without a reset where possible: FIN first,
    /// then discard request bytes already received (non-blocking, bounded),
    /// then close. Closing with unread bytes makes the kernel send RST,
    /// which can cut the refusal off at a client still sending a body.
    private static func closeAfterRefusal(_ fd: Int32) {
        shutdown(fd, Int32(SHUT_WR))
        var scratch = [UInt8](repeating: 0, count: 4096)
        var drained = 0
        while drained < 65_536 {
            let count = scratch.withUnsafeMutableBytes { pointer -> Int in
                guard let base = pointer.baseAddress else { return -1 }
                return recv(fd, base, pointer.count, Int32(MSG_DONTWAIT))
            }
            if count <= 0 { break }
            drained += count
        }
        close(fd)
    }

    /// Policy judging this request: the shared policy in open mode, or the
    /// presenting credential's grant in credentialed mode; `.rejected` when
    /// credentialed mode cannot authenticate the request (the verdict then
    /// answers 407). The presented token is never logged.
    private func admissionCredential(header: String) -> EgressAdmissionCredential {
        guard let grants else { return .open(policy) }
        guard let token = Self.proxyCredentialToken(header: header),
            let grant = grants[EgressProxyCredential(rawValue: token)]
        else {
            return .rejected
        }
        return .granted(grant.policy)
    }

    /// One constant 407 shape for missing, malformed, and unknown tokens
    /// (only the client's own target is echoed): no credential-validity hint.
    private func denyProxyAuthRequired(client: Int32, host: String, port: Int) {
        let response = EgressDenialResponse(reason: .deniedCredential, host: host, port: port)
        _ = EgressProxy.writeAll(client, bytes: response.bytes)
        record(EgressProxyDenial(host: host, port: port, reason: .deniedCredential, recordedAt: Date()))
        EgressProxy.closeAfterRefusal(client)
    }

    /// Presented proxy credential from a header block, or nil when absent or
    /// malformed. Accepts `Bearer <token>` and `Basic base64("<token>:...")`
    /// (the username carries the token: stock HTTP clients send `*_PROXY`
    /// URL userinfo as Basic). The first `Proxy-Authorization` field wins;
    /// field name match is case-insensitive, the token never crosses a line.
    static func proxyCredentialToken(header: String) -> String? {
        for line in header.components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard name.lowercased() == "proxy-authorization" else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard value.isEmpty == false else { return nil }
            let parts = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2 else { return nil }
            let scheme = parts[0].lowercased()
            let parameter = String(parts[1])
            if scheme == "bearer" {
                return validToken(parameter)
            }
            if scheme == "basic" {
                guard let decoded = Data(base64Encoded: parameter),
                    let pair = String(data: decoded, encoding: .utf8),
                    let mark = pair.firstIndex(of: ":")
                else {
                    return nil
                }
                return validToken(String(pair[..<mark]))
            }
            return nil
        }
        return nil
    }

    /// Hop-by-hop proxy credential removal for upstream forwards (LEAK-1,
    /// RFC 7235 section 3.2: a proxy MUST NOT forward Proxy-Authorization).
    /// Drops every `Proxy-Authorization` field line plus its obs-fold
    /// continuations, using the same name match as `proxyCredentialToken`
    /// (case-insensitive, trimmed) extended to colon-less malformed lines;
    /// all other bytes round-trip unchanged, so a header without the field
    /// is byte-identical after stripping.
    static func stripProxyAuthorization(header: String) -> String {
        var kept: [String] = []
        kept.reserveCapacity(16)
        var droppingContinuation = false
        for line in header.components(separatedBy: "\r\n") {
            if droppingContinuation, line.hasPrefix(" ") || line.hasPrefix("\t") {
                continue
            }
            droppingContinuation = false
            if isProxyAuthorizationLine(line) {
                droppingContinuation = true
                continue
            }
            kept.append(line)
        }
        return kept.joined(separator: "\r\n")
    }

    private static func isProxyAuthorizationLine(_ line: String) -> Bool {
        let lower = line.trimmingCharacters(in: .whitespaces).lowercased()
        guard lower.hasPrefix("proxy-authorization") else {
            return false
        }
        let rest = lower.dropFirst("proxy-authorization".count)
        return rest.isEmpty || rest.first == ":" || rest.first == " " || rest.first == "\t"
    }

    /// Non-empty token without whitespace or controls. Minted tokens are
    /// lowercase hex; anything else fails the grant lookup safely, but
    /// rejecting smuggling shapes here keeps the comparison input clean.
    private static func validToken(_ raw: String) -> String? {
        guard raw.isEmpty == false, raw.utf8.count <= 256 else { return nil }
        guard raw.allSatisfy({ character in
            guard let ascii = character.asciiValue else { return false }
            return ascii > 32 && ascii < 127
        }) else {
            return nil
        }
        return raw
    }

    /// Dials for a relay, denying with the precise reason on failure.
    /// Returns nil after denying; shared by the CONNECT and absolute-URI
    /// paths so the outcome mapping lives in one place. When the tunnel
    /// is already established (the SNI-checked path already sent 200),
    /// failure just closes and records instead of writing a 403 into a
    /// tunnel the client believes is open.
    private func dialUpstream(
        host: String, port: Int, external: Bool, allowedIPs: EgressAllowedIPs?, client: Int32, established: Bool = false
    ) -> Int32? {
        let reason: EgressDenialReason
        switch EgressProxy.dial(
            host: host, port: port, external: external, allowedIPs: allowedIPs, resolve: resolve, connect: connector
        ) {
        case .connected(let fd):
            return fd
        case .dnsFailed:
            reason = .dnsFailed
        case .addressFiltered:
            reason = .addressFiltered
        case .connectFailed:
            reason = .dialFailed
        }
        if established {
            close(client)
            record(EgressProxyDenial(host: host, port: port, reason: reason, recordedAt: Date()))
        } else {
            deny(client: client, host: host, port: port, reason: reason)
        }
        return nil
    }

    /// `outbound` sees each chunk headed upstream before it is written; false closes the relay.
    private func relay(client: Int32, upstream: Int32, outbound: (@Sendable (Int) -> Bool)? = nil) {
        let group = DispatchGroup()
        let activity = Mutex(Date())
        group.enter()
        relayQueue.async { [weak self] in
            EgressProxy.copy(
                from: client, to: upstream, activity: activity, shouldStop: { self?.isRunning() != true },
                admit: outbound)
            group.leave()
        }
        group.enter()
        relayQueue.async { [weak self] in
            EgressProxy.copy(from: upstream, to: client, activity: activity, shouldStop: { self?.isRunning() != true })
            group.leave()
        }
        group.notify(queue: relayQueue) {
            shutdown(client, Int32(SHUT_RDWR))
            shutdown(upstream, Int32(SHUT_RDWR))
            close(client)
            close(upstream)
        }
    }

    private enum HeaderRead {
        case success(header: String, leftover: [UInt8])
        case oversized
        case failure
    }

    private static func readHeaders(_ fd: Int32, maximumBytes: Int) -> HeaderRead {
        var bytes = [UInt8]()
        bytes.reserveCapacity(4096)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while bytes.count < maximumBytes {
            var readError: Int32 = 0
            let count = buffer.withUnsafeMutableBytes { pointer -> Int in
                guard let base = pointer.baseAddress else { return -1 }
                let received = recv(fd, base, pointer.count, 0)
                if received < 0 { readError = errno }
                return received
            }
            if count < 0 {
                if readError == EINTR { continue }
                return .failure
            }
            if count == 0 { return .failure }
            bytes.append(contentsOf: buffer[..<count])
            if let split = splitHeaders(bytes) {
                return .success(header: split.header, leftover: split.leftover)
            }
        }
        return .oversized
    }

    /// Header text through the first blank line plus any already-read bytes
    /// after it. A client that pipelines tunnel bytes with the CONNECT must
    /// not lose them. Non-UTF-8 headers never split and fail oversized
    /// instead: denied either way.
    private static func splitHeaders(_ bytes: [UInt8]) -> (header: String, leftover: [UInt8])? {
        guard bytes.count >= 4 else { return nil }
        for end in 4...bytes.count {
            let tail = bytes[(end - 4)..<end]
            if tail.elementsEqual([13, 10, 13, 10]) {
                guard let header = String(bytes: bytes[..<end], encoding: .utf8) else {
                    return nil
                }
                return (header, Array(bytes[end...]))
            }
        }
        return nil
    }

    /// Resolves one relay target to copied sockaddrs. The port is baked into
    /// each sockaddr by `getaddrinfo`, as before; `dial` connects exactly
    /// these addresses without resolving again.
    static func resolveDialCandidates(host: String, port: Int) -> [EgressDialCandidate] {
        var hints = addrinfo()
        memset(&hints, 0, MemoryLayout<addrinfo>.size)
        hints.ai_family = AF_UNSPEC
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let first = info else {
            return []
        }
        defer { freeaddrinfo(first) }
        var candidates: [EgressDialCandidate] = []
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let node = current {
            if let source = node.pointee.ai_addr, node.pointee.ai_addrlen > 0,
                node.pointee.ai_addrlen <= socklen_t(MemoryLayout<sockaddr_storage>.size)
            {
                var storage = sockaddr_storage()
                withUnsafeMutableBytes(of: &storage) { target in
                    let sourceBytes = UnsafeRawBufferPointer(
                        start: UnsafeRawPointer(source),
                        count: Int(node.pointee.ai_addrlen)
                    )
                    target.copyMemory(from: sourceBytes)
                }
                candidates.append(
                    EgressDialCandidate(
                        family: node.pointee.ai_family,
                        socktype: node.pointee.ai_socktype,
                        proto: node.pointee.ai_protocol,
                        address: storage,
                        length: node.pointee.ai_addrlen
                    )
                )
            }
            current = node.pointee.ai_next
        }
        return candidates
    }

    static func dial(host: String, port: Int, external: Bool) -> DialOutcome {
        dial(host: host, port: port, external: external, resolve: boundedResolver(budget: .processCeiling))
    }

    /// Longest the proxy waits for one name to resolve. `getaddrinfo` has no
    /// timeout of its own; past this the request is denied `dns-failed`.
    static let resolveTimeout: DispatchTimeInterval = .seconds(10)

    /// Production resolver: `getaddrinfo` under `resolveTimeout` and
    /// `budget` (a proxy's own budget, which also draws on the process
    /// ceiling).
    static func boundedResolver(
        budget: EgressResolverBudget
    ) -> @Sendable (String, Int) -> [EgressDialCandidate] {
        { host, port in
            resolveWithDeadline(
                host: host, port: port, timeout: resolveTimeout, budget: budget, resolve: resolveDialCandidates
            )
        }
    }

    /// Runs `resolve` off the calling thread and waits at most `timeout`.
    /// Fails closed with an empty answer (which `dial` records as
    /// `dns-failed`) when the lookup is late or the budget is spent. A late
    /// lookup keeps its budget slot until it returns, so a resolver that
    /// hangs every query cannot pile up unbounded blocked threads; its
    /// answer is dropped, never dialed. While the deadline runs a lookup
    /// costs two threads (this caller waiting, a worker in `getaddrinfo`);
    /// past it only the worker stays blocked, bounded by the budget.
    static func resolveWithDeadline(
        host: String,
        port: Int,
        timeout: DispatchTimeInterval,
        budget: EgressResolverBudget,
        resolve: @escaping @Sendable (String, Int) -> [EgressDialCandidate]
    ) -> [EgressDialCandidate] {
        guard budget.acquire() else { return [] }
        let answer = Mutex<[EgressDialCandidate]?>(nil)
        let done = DispatchSemaphore(value: 0)
        let lookup = { @Sendable in
            let candidates = resolve(host, port)
            answer.withLock { $0 = candidates }
            budget.release()
            done.signal()
        }
        DispatchQueue.global(qos: .userInitiated).async(execute: lookup)
        guard done.wait(timeout: .now() + timeout) == .success else { return [] }
        return answer.withLock { $0 } ?? []
    }

    /// Dial one relay upstream. `external == false` replaces the
    /// public-unicast filter with a loopback-only candidate check, so it
    /// is only valid for hosts the policy already admitted via
    /// `allowsLoopbackTarget`; both directions verify every resolved
    /// candidate, never just the name.
    ///
    /// The external verdict is consensus over the whole answer set, mirroring
    /// the admission GET door (`selectHTTPAddresses`): when any resolved
    /// address fails the public-unicast filter the name is refused without
    /// dialing, so a resolver that can poison or mix one answer into the set
    /// cannot steer the relay onto a remaining address. A compromised
    /// resolver must not rebind an admitted name onto loopback, LAN,
    /// link-local, or metadata addresses and have the proxy relay there.
    /// The dialed sockaddr is the filtered one, so there is no
    /// check-to-use race.
    ///
    /// `allowedIPs` (an owner-set endpoint's private ranges, carried only by
    /// a policy admission) widens the external check exactly as far as
    /// `externalAnswerAdmitted` says and changes nothing else: the same
    /// single resolution is checked and the same sockaddrs are connected,
    /// so an answer that rebinds between check and connect is never used.
    static func dial(
        host: String,
        port: Int,
        external: Bool,
        allowedIPs: EgressAllowedIPs? = nil,
        resolve: (String, Int) -> [EgressDialCandidate],
        connect: (EgressDialCandidate) -> Int32? = connectCandidate,
        localAddresses: () -> Set<EgressIPAddress>? = localInterfaceAddresses
    ) -> DialOutcome {
        let candidates = resolve(host, port)
        guard candidates.isEmpty == false else { return .dnsFailed }
        if external {
            guard externalAnswerAdmitted(candidates, allowedIPs: allowedIPs, localAddresses: localAddresses) else {
                return .addressFiltered
            }
        } else {
            // Loopback dials verify the candidates, not just the name:
            // a resolver that answers `localhost` with a non-loopback
            // address (search-domain expansion, misconfiguration) must
            // not turn the name check into an unfiltered dial.
            for candidate in candidates {
                var storage = candidate.address
                let loopback = withUnsafePointer(to: &storage) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1, isLoopbackAddress)
                }
                if loopback == false {
                    return .addressFiltered
                }
            }
        }
        for candidate in candidates {
            if let fd = connect(candidate) {
                return .connected(fd)
            }
        }
        return .connectFailed
    }

    /// External answer-set verdict, consensus over every address. Without
    /// `allowedIPs` every address must be public unicast. With them an
    /// all-public answer passes as before; any other answer passes only
    /// when every address, public ones included, is covered by the list
    /// and outside the `never` ranges (`EgressAllowedIPs.covers`), so a
    /// mixed answer with one uncovered address is refused whole.
    ///
    /// A listed range can include this machine's own interface address
    /// (192.168.1.0/24 with the Mac at 192.168.1.10), which would hand the
    /// cage every host service on that port. So a non-public answer is
    /// also refused when any address equals a local interface address,
    /// and when the interfaces cannot be listed (`localAddresses` nil).
    /// The interface set is a snapshot taken per dial. Other routes back
    /// to the host (a Docker or Lima host-gateway address, a NAT that
    /// hairpins to it) are not detected; the owner's list is the control
    /// there.
    static func externalAnswerAdmitted(
        _ candidates: [EgressDialCandidate],
        allowedIPs: EgressAllowedIPs?,
        localAddresses: () -> Set<EgressIPAddress>? = localInterfaceAddresses
    ) -> Bool {
        let allPublic = candidates.allSatisfy { candidate in
            var storage = candidate.address
            return withUnsafePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1, isPublicUnicast)
            }
        }
        if allPublic { return true }
        guard let allowedIPs, let local = localAddresses() else { return false }
        return candidates.allSatisfy { candidate in
            guard let address = coverageAddress(of: candidate) else { return false }
            return allowedIPs.covers(address) && local.contains(address) == false
        }
    }

    /// Every address on this machine's interfaces (`getifaddrs`), folded
    /// like a coverage address; IPv6 scope ids are ignored so a scoped
    /// local address still matches its bytes. Nil when the interfaces
    /// cannot be listed.
    static func localInterfaceAddresses() -> Set<EgressIPAddress>? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }
        return interfaceAddresses(from: head)
    }

    /// The IPv4 and IPv6 addresses in one `getifaddrs` list. Nil when it
    /// holds none: a listing without even loopback is not trusted to
    /// prove an answer is not this machine.
    static func interfaceAddresses(from head: UnsafeMutablePointer<ifaddrs>?) -> Set<EgressIPAddress>? {
        var addresses = Set<EgressIPAddress>()
        var cursor = head
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            guard let raw = entry.pointee.ifa_addr else { continue }
            let address: EgressIPAddress?
            switch Int32(raw.pointee.sa_family) {
            case AF_INET:
                address = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { socket in
                    withUnsafeBytes(of: socket.pointee.sin_addr) { EgressIPAddress(ipv4: Array($0)) }
                }
            case AF_INET6:
                address = raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { socket in
                    withUnsafeBytes(of: socket.pointee.sin6_addr) { EgressIPAddress(ipv6: Array($0)) }
                }
            default:
                address = nil
            }
            if let address { addresses.insert(address) }
        }
        return addresses.isEmpty ? nil : addresses
    }

    /// The address one candidate dials, for `allowed_ips` coverage. Nil
    /// (refused) for an unknown family, a length short of the family's
    /// sockaddr, or an IPv6 address with a scope id: a scoped dial picks
    /// an interface the owner's list does not name. IPv4-mapped IPv6
    /// folds to IPv4 (`EgressIPAddress`).
    static func coverageAddress(of candidate: EgressDialCandidate) -> EgressIPAddress? {
        var storage = candidate.address
        switch Int32(storage.ss_family) {
        case AF_INET:
            guard candidate.length >= socklen_t(MemoryLayout<sockaddr_in>.size) else { return nil }
            return withUnsafePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { socket in
                    withUnsafeBytes(of: socket.pointee.sin_addr) { EgressIPAddress(ipv4: Array($0)) }
                }
            }
        case AF_INET6:
            guard candidate.length >= socklen_t(MemoryLayout<sockaddr_in6>.size) else { return nil }
            return withUnsafePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { socket in
                    guard socket.pointee.sin6_scope_id == 0 else { return nil }
                    return withUnsafeBytes(of: socket.pointee.sin6_addr) { EgressIPAddress(ipv6: Array($0)) }
                }
            }
        default:
            return nil
        }
    }

    /// Production connect for one vetted candidate: a fresh socket and a
    /// bounded connect to exactly that sockaddr.
    static func connectCandidate(_ candidate: EgressDialCandidate) -> Int32? {
        let fd = socket(candidate.family, candidate.socktype | egressSocketCloexec, candidate.proto)
        guard fd >= 0 else { return nil }
        var storage = candidate.address
        let connected = withUnsafePointer(to: &storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                connectWithTimeout(fd, address: address, length: candidate.length, seconds: 10)
            }
        }
        guard connected else {
            close(fd)
            return nil
        }
        return fd
    }

    /// True when `address` is loopback: 127.0.0.0/8, ::1, or an
    /// IPv4-mapped loopback. Unknown families fail closed.
    static func isLoopbackAddress(_ address: UnsafePointer<sockaddr>?) -> Bool {
        guard let address else { return false }
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { socket in
                UInt32(bigEndian: socket.pointee.sin_addr.s_addr) & 0xFF00_0000 == 0x7F00_0000
            }
        case AF_INET6:
            return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { socket in
                withUnsafeBytes(of: socket.pointee.sin6_addr) { raw in
                    guard raw.count == 16 else { return false }
                    let bytes = (0..<16).map { raw[$0] }
                    if bytes.prefix(15).allSatisfy({ $0 == 0 }), bytes[15] == 1 {
                        return true
                    }
                    if Array(bytes.prefix(12)) == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF] {
                        return bytes[12] == 127
                    }
                    return false
                }
            }
        default:
            return false
        }
    }

    /// True when `address` is public unicast by the dial-address table
    /// (`DialAddress`). The proxy dials this sockaddr, so an IPv6 form with
    /// a fixed IPv4 embedding (mapped, translated, compatible, the NAT64
    /// well-known prefix, 6to4) takes the judgment of the IPv4 address the
    /// dial reaches: on a NAT64/DNS64 network every IPv4-only service
    /// resolves into 64:ff9b::/96. Unknown families fail closed.
    static func isPublicUnicast(_ address: UnsafePointer<sockaddr>?) -> Bool {
        guard let address else { return false }
        let bytes: [UInt8]
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { socket in
                withUnsafeBytes(of: socket.pointee.sin_addr) { Array($0) }
            }
        case AF_INET6:
            bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { socket in
                withUnsafeBytes(of: socket.pointee.sin6_addr) { Array($0) }
            }
        default:
            return false
        }
        return DialAddress.judgment(followingEmbeddedIPv4: bytes) == .publicUnicast
    }

    private static func connectWithTimeout(
        _ fd: Int32,
        address: UnsafePointer<sockaddr>?,
        length: socklen_t,
        seconds: Int
    ) -> Bool {
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else { return false }
        let result = connect(fd, address, length)
        if result == 0 {
            _ = fcntl(fd, F_SETFL, flags)
            return true
        }
        guard errno == EINPROGRESS else { return false }
        var item = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&item, 1, Int32(seconds * 1000))
        guard ready > 0 else { return false }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
            return false
        }
        _ = fcntl(fd, F_SETFL, flags)
        return true
    }

    /// Reads exactly one TLS record (the ClientHello) from a just-established
    /// CONNECT client, starting from bytes already read past the headers.
    /// The client's 10-second socket timeout bounds the wait. Nil on EOF,
    /// error, a non-handshake first byte, or an oversized record.
    static func readClientHello(client: Int32, initial: [UInt8]) -> [UInt8]? {
        var bytes = initial
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            if bytes.count >= 5 {
                guard bytes[0] == 0x16 else { return nil }
                let length = Int(bytes[3]) << 8 | Int(bytes[4])
                guard length <= 16_384 else { return nil }
                if bytes.count >= 5 + length { return bytes }
            }
            guard bytes.count <= 16_389 else { return nil }
            let count = chunk.withUnsafeMutableBytes { pointer -> Int in
                guard let base = pointer.baseAddress else { return -1 }
                return recv(client, base, pointer.count, 0)
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            bytes += chunk[..<count]
        }
    }

    private static func copy(
        from source: Int32, to destination: Int32, activity: borrowing Mutex<Date>, shouldStop: @escaping () -> Bool,
        admit: ((Int) -> Bool)? = nil
    ) {
        var buffer = [UInt8](repeating: 0, count: 32_768)
        while shouldStop() == false {
            var item = pollfd(fd: source, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, 1000)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                // Idle bound shared by both directions: a tunnel neither
                // side speaks on for an hour is closed instead of holding
                // descriptors forever.
                if activity.withLock({ Date().timeIntervalSince($0) }) >= 3600 { break }
                continue
            }
            activity.withLock { $0 = Date() }
            if item.revents & Int16(POLLERR | POLLNVAL) != 0 { break }
            let count = buffer.withUnsafeMutableBytes { pointer -> Int in
                guard let base = pointer.baseAddress else { return -1 }
                return recv(source, base, pointer.count, 0)
            }
            if count <= 0 { break }
            if let admit, admit(count) == false { break }
            if writeAll(destination, bytes: Array(buffer[..<count])) == false { break }
            if item.revents & Int16(POLLHUP) != 0 { break }
        }
        shutdown(source, Int32(SHUT_RD))
        shutdown(destination, Int32(SHUT_WR))
    }

    @discardableResult
    private static func writeAll(_ fd: Int32, bytes: [UInt8]) -> Bool {
        // On Darwin too: suppressSIGPIPE is refused on a socket whose peer
        // is already gone, and its result is not checked.
        let flags = Int32(MSG_NOSIGNAL)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { pointer -> Int in
                guard let base = pointer.baseAddress else { return -1 }
                return send(fd, base.advanced(by: offset), bytes.count - offset, flags)
            }
            if written <= 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += written
        }
        return true
    }

    /// A `send` on a closed peer must fail, not kill the host with SIGPIPE.
    /// Best effort on Darwin; every send also passes MSG_NOSIGNAL.
    private static func suppressSIGPIPE(_ fd: Int32) {
        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    private static func setTimeout(_ fd: Int32, seconds: Int) {
        var value = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func port(of address: UnsafePointer<sockaddr>) -> UInt16 {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { socket in
                UInt16(bigEndian: socket.pointee.sin_port)
            }
        case AF_INET6:
            return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { socket in
                UInt16(bigEndian: socket.pointee.sin6_port)
            }
        default:
            return 0
        }
    }

    /// Through `StderrWriter`: `FileHandle.write` raised on a closed stderr.
    private static func complain(_ text: String) {
        StderrWriter.write(Data((text + "\n").utf8))
    }

    /// Module-visible so the supervisor can chain review-queue intake
    /// ahead of the production denial log without replacing it.
    static func productionDenialLog() -> @Sendable (EgressProxyDenial) -> Void {
        { denial in
            recordDenial(denial)
        }
    }

    private static func recordDenial(_ denial: EgressProxyDenial) {
        guard let configDirectory = HomeDirectory.processConfigDirectory() else {
            complain("rv.egress: denial log skipped (HOME unavailable) host=\(denial.host) reason=\(denial.reason.rawValue)")
            return
        }
        _ = writeDenial(
            denial, to: RVPolicyPaths.egressDenialsFile(inConfigDir: configDirectory), diagnose: complain
        )
    }

    /// Appends one denial line to `url`. Returns true only when the line is
    /// persisted. Every failure path reports through `diagnose` (stderr in
    /// production) instead of dropping the record silently: the CONNECT was
    /// already denied either way, so enforcement stays fail-closed and only
    /// the audit persistence can fail.
    @discardableResult
    static func writeDenial(
        _ denial: EgressProxyDenial,
        to url: URL,
        diagnose: (String) -> Void
    ) -> Bool {
        var record = [
            "host": denial.host,
            "port": String(denial.port),
            "reason": denial.reason.rawValue,
            "recordedAt": String(denial.recordedAt.timeIntervalSince1970),
        ]
        if let binaryPath = denial.binaryPath {
            record["binary"] = binaryPath
        }
        guard let data = try? JSONSerialization.data(withJSONObject: record),
            let line = String(data: data, encoding: .utf8)
        else {
            diagnose("rv.egress: denial log encode failed host=\(denial.host) reason=\(denial.reason.rawValue)")
            return false
        }
        do {
            try JSONLAppendLog.append(Data(line.utf8), to: url, sync: false)
            return true
        } catch {
            let detail: String
            switch error {
            case .directory: detail = "directory failed path=\(url.path)"
            case .lock(let code): detail = "lock failed path=\(url.path) errno=\(code)"
            case .open(let code): detail = "create failed path=\(url.path) errno=\(code)"
            case .notRegularFile: detail = "create failed path=\(url.path) error=not a regular file"
            case .write(let code): detail = "append failed path=\(url.path) errno=\(code)"
            case .sync(let code): detail = "sync failed path=\(url.path) errno=\(code)"
            }
            diagnose("rv.egress: denial log \(detail)")
            return false
        }
    }
}

/// One-shot handoff from a review hook to the waiting serve thread. Only
/// the first answer counts; a late answer after `take` timed out is
/// harmless (nobody reads it).
private final class ProposalAnswer: Sendable {
    private let state = Mutex<(answered: Bool, id: String?)>((false, nil))
    private let ready = DispatchSemaphore(value: 0)

    func fill(_ id: String?) {
        let first = state.withLock { state -> Bool in
            guard state.answered == false else { return false }
            state = (true, id)
            return true
        }
        if first { ready.signal() }
    }

    func take(waiting seconds: TimeInterval) -> String? {
        guard ready.wait(timeout: .now() + seconds) == .success else { return nil }
        return state.withLock { $0.id }
    }
}

/// Caps how many host lookups may be outstanding at once. A lookup that
/// outlives the proxy's deadline still holds its slot until `getaddrinfo`
/// returns; once the budget is spent, new requests deny `dns-failed`
/// without resolving. Each proxy owns a `perProxyLimit` budget whose
/// `parent` is `processCeiling`, so a runtime that hangs its own lookups
/// exhausts only its own slots while total blocked threads stay bounded.
final class EgressResolverBudget: Sendable {
    static let perProxyLimit = 32
    static let processCeiling = EgressResolverBudget(limit: 128)

    let limit: Int
    /// Also charged on every acquire; nil for a root budget.
    let parent: EgressResolverBudget?
    private let inFlight = Mutex(0)

    init(limit: Int, parent: EgressResolverBudget? = nil) {
        self.limit = limit
        self.parent = parent
    }

    func acquire() -> Bool {
        let local = inFlight.withLock { count in
            guard count < limit else { return false }
            count += 1
            return true
        }
        guard local else { return false }
        guard parent?.acquire() ?? true else {
            inFlight.withLock { $0 -= 1 }
            return false
        }
        return true
    }

    func release() {
        inFlight.withLock { $0 -= 1 }
        parent?.release()
    }
}

/// Linux: every socket the proxy makes or accepts is close-on-exec from
/// the start, so a process another thread spawns meanwhile cannot get one.
/// macOS has no such flag; rv's spawns there close everything not given
/// (`POSIX_SPAWN_CLOEXEC_DEFAULT`).
#if os(Linux)
private let egressSocketCloexec = Int32(SOCK_CLOEXEC.rawValue)

/// glibc's `accept4`, which the Glibc module does not export (it is
/// declared only under `_GNU_SOURCE`).
@_silgen_name("accept4")
private func systemAccept4(
    _ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>?, _ length: UnsafeMutablePointer<socklen_t>?, _ flags: Int32
) -> Int32

private func egressAccept(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>, _ length: UnsafeMutablePointer<socklen_t>) -> Int32 {
    systemAccept4(fd, address, length, egressSocketCloexec)
}
#else
private let egressSocketCloexec: Int32 = 0

private func egressAccept(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>, _ length: UnsafeMutablePointer<socklen_t>) -> Int32 {
    accept(fd, address, length)
}
#endif
