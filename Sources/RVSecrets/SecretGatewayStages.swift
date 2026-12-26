import Dispatch
import Foundation
import RVIsolationCore

// One request goes through `admit`, `approve` and `forward`, in that order.
// `admit` returns a `GatewayAdmitted`, `approve` takes it and returns a
// `GatewayApproved`, and that is all `forward` takes. Only this file can make
// them (`GatewayStageSeal`), so a request that skipped the peer check or a
// human's yes cannot be forwarded.

/// Held by every stage value. No other file can name it, so no other file
/// can write an initializer for one, in an extension either.
private struct GatewayStageSeal {}

/// What the agent sent. Read once and never changed.
struct GatewayCall {
    let sent: GatewayRequestHead
    let route: GatewayRoute
    /// `sent` without the headers that may not go upstream. Placeholders are
    /// still in it.
    let forwardable: GatewayRequestHead
    let started: DispatchTime

    init(_ head: GatewayRequestHead, route: GatewayRoute, started: DispatchTime) {
        sent = head
        self.route = route
        var forwardable = head
        forwardable.headers = GatewayHeaders.forwardable(head.headers)
        self.forwardable = forwardable
        self.started = started
    }

    /// For records: placeholders redacted, no query.
    var path: String { SecretPlaceholder.redactedPath(sent.target) }
}

/// The request with the real value in it. Head, entry, surfaces and echoes
/// come from one read of the entry. When the entry may have changed the
/// whole value is made again, never patched, so none of them goes stale.
struct GatewaySpend {
    let call: GatewayCall
    let token: String
    let entry: SecretGateway.Entry
    let head: GatewayRequestHead
    let surfaces: Set<GatewaySurface>
    let echoes: [GatewaySubstitution.Echo]
    /// Every live entry the request names, the first one first. Once it is
    /// admitted that is `entry` alone.
    let presented: [SecretGateway.Entry]
    fileprivate let seal: GatewayStageSeal

    /// The upstream URL's own path, which rules match in front of the route's.
    var basePath: String { SecretGateway.live(entry, token: token).basePath }
}

/// It names one placeholder, its peer is in that entry's runtime, and the
/// value is current and unexpired.
struct GatewayAdmitted {
    let spend: GatewaySpend
    let url: URL
    fileprivate let seal: GatewayStageSeal

    /// Nil when the rewritten target does not name a URL under the entry's upstream.
    fileprivate init?(_ spend: GatewaySpend) {
        guard let url = GatewayRoute(target: spend.head.target)?.upstreamURL(base: spend.entry.upstream)
        else { return nil }
        self.spend = spend
        self.url = url
        seal = GatewayStageSeal()
    }
}

/// The edge rules passed it, and a human did where a rule asks for one. The
/// body is the one they were asked about.
struct GatewayApproved {
    let admitted: GatewayAdmitted
    let body: Data
    let edgeLog: String?
    fileprivate let seal: GatewayStageSeal

    fileprivate init(_ admitted: GatewayAdmitted, body: Data, edgeLog: String?) {
        self.admitted = admitted
        self.body = body
        self.edgeLog = edgeLog
        seal = GatewayStageSeal()
    }
}

/// Why a request went no further.
enum GatewayStop: Error {
    /// `runtime` is the one the placeholder was leased to, when one was named.
    case refused(GatewayRefusal, runtime: String?, presentedLive: Bool)
    /// No slot was free: answered `503`, with no record.
    case busy
    /// The gateway already answered (a git push gets git's own protocol).
    case answered

    static func refused(_ refusal: GatewayRefusal, _ presented: [SecretGateway.Entry]) -> GatewayStop {
        .refused(refusal, runtime: presented.first?.runtime, presentedLive: presented.isEmpty == false)
    }
}

/// One connection's hold on a pool of connection slots. Given back once,
/// when the value ends.
struct GatewaySlot: ~Copyable {
    private var pool: DispatchSemaphore

    /// Nil when every slot of `pool` is taken.
    init?(of pool: DispatchSemaphore) {
        guard pool.wait(timeout: .now()) == .success else { return nil }
        self.pool = pool
    }

    /// Takes a slot of `other` and then gives this one back. False, still
    /// holding this one, when `other` has none.
    mutating func move(to other: DispatchSemaphore) -> Bool {
        guard other.wait(timeout: .now()) == .success else { return false }
        pool.signal()
        pool = other
        return true
    }

    deinit { pool.signal() }
}

extension SecretGateway {
    /// Swaps the placeholder for the value the entry holds now. Checks the
    /// placeholder's own policy: surfaces, route and allow rules.
    private func spend(_ call: GatewayCall) throws(GatewayStop) -> GatewaySpend {
        // Each entry is read once, also when its placeholder is named twice.
        var read: [(token: String, entry: Entry)] = []
        func lookup(_ token: String) -> Entry? {
            if let seen = read.first(where: { $0.token == token }) { return seen.entry }
            guard let entry = entry(token) else { return nil }
            read.append((token, entry))
            return entry
        }
        let found: Result<GatewaySubstitution.Applied, GatewayRefusal>
        if let authorization = call.forwardable.header("Authorization"), AWSSigV4.isSigV4(authorization) {
            // Re-signed, not substituted: no value leaves encoded, so there are no echoes to scrub.
            found = admitAWS(call.forwardable, route: call.route, authorization: authorization, lookup: lookup)
        } else {
            found = GatewaySubstitution.apply(call.forwardable, route: call.route) { token in
                lookup(token).map { Self.live($0, token: token) }
            }
        }
        let presented = read.map(\.entry)
        switch found {
        case .failure(let refusal):
            throw .refused(refusal, presented)
        case .success(let applied):
            guard let entry = lookup(applied.used.token) else {
                throw .refused(.unknownPlaceholder, presented)
            }
            return GatewaySpend(
                call: call, token: applied.used.token, entry: entry, head: applied.head, surfaces: applied.surfaces,
                echoes: applied.echoes, presented: presented, seal: GatewayStageSeal())
        }
    }

    /// The connection is the placeholder's own runtime, and the value is as
    /// current as its refresh policy asks. Expiry and refresh apply once the
    /// placeholder has passed its own policy, so a misuse is never reported
    /// as an expiry, and only the placeholder's own runtime triggers a refresh.
    ///
    /// `early` is what the peer was found to be before its head was read.
    func admit(
        _ call: GatewayCall, client: Int32, early: GatewayPeerVerdict, slot: inout GatewaySlot
    ) throws(GatewayStop) -> GatewayAdmitted {
        let first = try spend(call)
        if let failure = verifyPeer(client, first.presented) {
            throw .refused(failure.refusal, runtime: failure.entry?.runtime, presentedLive: true)
        }
        // Two placeholders of one secret, both this peer's own. Expiry, rules
        // and scrubbing follow one entry, so the other would escape them.
        guard first.presented.count == 1 else { throw .refused(.repeatedPlaceholder, first.presented) }
        switch early {
        case .member:
            break
        case .outsider:
            // Outside every runtime a moment ago: refused even if it passed now.
            throw .refused(.runtimeUnverified, first.presented)
        case .unverifiable:
            // Could not be placed a moment ago, placed now by the full
            // check, which decides: the request moves to a runtime's slot.
            guard slot.move(to: slots) else { throw .busy }
        }
        return try current(first)
    }

    /// Rotation and expiry applied, then the whole request substituted again
    /// from the entry as it is now.
    private func current(_ earlier: GatewaySpend) throws(GatewayStop) -> GatewayAdmitted {
        if let refusal = prepare(earlier.token) { throw .refused(refusal, earlier.presented) }
        let now: GatewaySpend
        do {
            now = try spend(earlier.call)
        } catch {
            // Revoked since: the runtime it was leased to is known only from before.
            guard case .refused(let refusal, _, _) = error else { throw error }
            throw .refused(refusal, earlier.presented)
        }
        guard let admitted = GatewayAdmitted(now) else { throw .refused(.unknownPlaceholder, now.presented) }
        return admitted
    }

    /// The edge rules, then the secret's own `approve` rules. A hold can last
    /// seconds: what the human approved is the request, not the entry as it
    /// was then, so afterwards the entry is checked and substituted afresh.
    func approve(
        _ admitted: GatewayAdmitted, body: Data, client: Int32
    ) throws(GatewayStop) -> GatewayApproved {
        let edgeLog: String?
        var held = admitted.spend.entry.approvals.isEmpty == false
        switch edge(admitted, body: body, client: client) {
        case .proceed(let asked, let log):
            held = held || asked
            edgeLog = log
        case .refuse(let refusal): throw .refused(refusal, admitted.spend.presented)
        case .answered: throw .answered
        }
        if let refusal = approval(admitted, body: body) { throw .refused(refusal, admitted.spend.presented) }
        return GatewayApproved(held ? try current(admitted.spend) : admitted, body: body, edgeLog: edgeLog)
    }

    /// Records the request, sends it, and streams the answer back scrubbed.
    func forward(_ approved: GatewayApproved, client: Int32) throws(GatewayStop) {
        let spend = approved.admitted.spend
        let call = spend.call
        let body = approved.body
        let entry = spend.entry
        let url = approved.admitted.url
        let method = call.sent.method
        var headers = spend.head.headers
        if let signing = entry.signingBinding {
            switch awsSigned(
                entry, binding: signing, method: method, url: url, headers: headers, body: body,
                payloadMode: call.forwardable.header("X-Amz-Content-Sha256"))
            {
            case .failure(let refusal): throw .refused(refusal, spend.presented)
            case .success(let signed): headers = signed
            }
        }
        var record = SecretUseRecord(
            secret: entry.secret, runtime: entry.runtime, upstreamHost: url.host, method: method, path: call.path,
            status: 0, upstreamStatus: nil, activity: .brokered, refusal: nil, reason: approved.edgeLog,
            surfaces: GatewaySurface.ordered(spend.surfaces).map(\.rawValue), fingerprint: entry.fingerprint,
            responseBytes: 0, durationMilliseconds: 0, stage: .forward)
        // Fail closed: a request the audit log cannot hold does not leave.
        guard audit(record) else { throw .refused(.auditUnavailable, spend.presented) }
        let placeholder = Array(SecretPlaceholder(token: spend.token, prefix: entry.prefix).text.utf8)
        let sink = GatewayResponseWriter(
            fd: client,
            method: method,
            // Earlier generations too: an upstream may still echo a value it held before rotation.
            scrub: entry.scrubbed.map { ($0.bytes, placeholder) } + spend.echoes,
            // A call that mints credentials answers with a new key the scrubber has never seen.
            tripwires: entry.signingBinding?.isS3 == false ? [GatewayResponseWriter.mintedCredentialsField] : [],
            pace: GatewayClientPace(window: TimeInterval(clientSendTimeout), minimumBytes: clientMinimumBytes),
            rejected: entry.rejectedAdvice
        )
        // Identity encoding so the scrubber sees the bytes the agent will get.
        headers.append(GatewayHeaders.identityEncoding)
        transport.send(SecretUpstreamRequest(method: method, url: url, headers: headers, body: body), sink)
        record.stage = .complete
        record.status = sink.status
        record.upstreamStatus = sink.upstreamStatus
        record.activity = sink.upstreamStatus == nil ? .error : .brokered
        if let refusal = sink.refusal {
            record.activity = .refused
            record.refusal = refusal
        }
        record.reason = sink.failure
        record.responseBytes = sink.bytesWritten
        record.durationMilliseconds = Self.milliseconds(since: call.started)
        _ = audit(record)
    }
}
