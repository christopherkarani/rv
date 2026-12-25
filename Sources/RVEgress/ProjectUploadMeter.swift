import Dispatch
import Foundation
import RVDomain
import RVIPC
import Synchronization
import RVIsolationCore
import RVSecrets

/// Plan piece 4.5 at the proxy: what a project's boxes send to hosts rv
/// hasn't seen, counted as the egress proxy relays it toward the host (TLS
/// records included, nothing decrypted). One per project: the workspace
/// supervisor owns it and every runtime's proxy feeds it, so agents in one
/// project share one count and one answer per host.
///
/// Small uploads pass and are logged (the first time a host is counted).
/// The write that takes a host past ``UnknownHostUploadMeter/threshold``
/// is held and asked about once, through the same approval surface as a
/// gateway ask (the runtime's admission channel, so it needs the runtime's
/// agent identity). Yes holds for that host for the project's life; no
/// refuses it from then on. A request held past the wait is closed and the
/// ask stays open: the next write to that host picks up the answer.
package final class ProjectUploadMeter: Sendable {
    /// What rv logs about one site (``UploadSite``), or about all of them.
    package enum Line: Sendable, Equatable {
        /// First bytes to a site rv hasn't seen: passed and counted.
        case counting(host: String, total: Int)
        /// Past the threshold: the user is asked.
        case asked(host: String, total: Int)
        /// Past the budget for all unknown sites together: the user is asked.
        case askedAll(host: String, total: Int)
        case allowed(host: String)
        case refused(host: String)
        /// No approval surface to ask (no agent identity, service down):
        /// the write is refused and the next one asks again.
        case unavailable(host: String)

        var text: String {
            switch self {
            case .counting(let host, let total):
                "Upload to \(host), a host rv hasn't seen: \(total) bytes so far, passed"
            case .asked(let host, let total):
                "Upload to \(host) passed \(UnknownHostUploadMeter.threshold / 1024) KB (\(total / 1024) KB); rv is asking you"
            case .askedAll(let host, let total):
                "Uploads to hosts rv hasn't seen passed \(total / 1024) KB in all (now \(host)); rv is asking you"
            case .allowed(let host):
                host == UnknownHostUploadMeter.allSites
                    ? "Uploads to new hosts allowed for this project (each still asks past its own limit)"
                    : "Uploads to \(host) allowed for this project"
            case .refused(let host):
                host == UnknownHostUploadMeter.allSites
                    ? "Uploads to new hosts refused for this project"
                    : "Uploads to \(host) refused for this project"
            case .unavailable(let host): "Upload to \(host) refused: rv had no one to ask"
            }
        }
    }

    private struct Parked: Sendable {
        var approval: CreatedActionApproval
        var approver: SecretRequestApprover
        var digest: String
    }

    private struct State: Sendable {
        var meter: UnknownHostUploadMeter
        /// By ask key: a site, or ``UnknownHostUploadMeter/allSites``.
        var parked: [String: Parked] = [:]
        /// Ask keys whose approval is being filed right now.
        var filing: Set<String> = []
        var logged: Set<String> = []
    }

    private let state: Mutex<State>
    let timing: GatewayApprovalTiming
    private let log: @Sendable (Line) -> Void

    package init(
        threshold: Int = UnknownHostUploadMeter.threshold,
        budget: Int? = nil,
        timing: GatewayApprovalTiming = .standard,
        log: @escaping @Sendable (Line) -> Void = { StderrWriter.write(Data(($0.text + "\n").utf8)) }
    ) {
        self.state = Mutex(State(meter: UnknownHostUploadMeter(threshold: threshold, budget: budget)))
        self.timing = timing
        self.log = log
    }

    /// The bytes counted toward `host`'s site so far.
    func sent(to host: String) -> Int {
        state.withLock { $0.meter.sent(to: host) }
    }

    /// Called before the proxy writes `bytes` toward `host`. True forwards
    /// them; false closes the connection. `approver` is the asking
    /// runtime's admission channel (nil before its spawn finished).
    func admit(host: String, bytes: Int, approver: SecretRequestApprover?) -> Bool {
        let host = host.lowercased()
        let site = UploadSite.of(host)
        enum Step {
            case pass(log: Line?)
            case refuse
            case ask(key: String, total: Int)
            case wait(key: String, Parked)
            case busy
        }
        let step = state.withLock { state -> Step in
            let event = state.meter.record(host: host, bytes: bytes)
            switch event {
            case .known, .allowed:
                return .pass(log: nil)
            case .counting(let total):
                return .pass(log: state.logged.insert(site).inserted ? .counting(host: site, total: total) : nil)
            case .refused:
                return .refuse
            case .askNow(let total), .askAllNow(let total):
                let key = UnknownHostUploadMeter.askKey(host: host, event: event)
                state.filing.insert(key)
                return .ask(key: key, total: total)
            case .awaitingAnswer:
                guard let key = state.meter.pendingKey(host: host) else { return .busy }
                if let parked = state.parked[key] { return .wait(key: key, parked) }
                // Another relay is filing this very ask: hold nothing, refuse this write.
                guard state.filing.contains(key) == false else { return .busy }
                state.filing.insert(key)
                let total = key == UnknownHostUploadMeter.allSites ? state.meter.sentToAll : state.meter.sent(to: host)
                return .ask(key: key, total: total)
            }
        }
        switch step {
        case .pass(let line):
            if let line { log(line) }
            return true
        case .refuse, .busy:
            return false
        case .ask(let key, let total):
            log(key == UnknownHostUploadMeter.allSites ? .askedAll(host: site, total: total) : .asked(host: site, total: total))
            return ask(key: key, host: host, total: total, approver: approver)
        case .wait(let key, let parked):
            return resolve(parked, key: key, host: host)
        }
    }

    private func ask(key: String, host: String, total: Int, approver: SecretRequestApprover?) -> Bool {
        let action = key == UnknownHostUploadMeter.allSites
            ? Self.allSitesAction(host: UploadSite.of(host), total: total) : Self.action(host: key, total: total)
        let proposed = ProposedAction.secretRequest(action)
        guard let approver, let subject = approver.subject(), subject.agent?.isUsable == true,
            let created = approver.asker.createApproval(
                subject: subject, action: proposed, reason: .mandatoryHuman,
                policyContext: key == UnknownHostUploadMeter.allSites
                    ? "edge: uploads to hosts rv hasn't seen, past the project's budget"
                    : "edge: upload to \(key), a host rv hasn't seen")
        else {
            state.withLock { _ = $0.filing.remove(key) }
            log(.unavailable(host: UploadSite.of(host)))
            return false
        }
        let parked = Parked(approval: created, approver: approver, digest: CanonicalActionDigest.sha256Hex(of: proposed))
        state.withLock {
            $0.parked[key] = parked
            $0.filing.remove(key)
        }
        return resolve(parked, key: key, host: host)
    }

    /// Waits up to the timing's wait for the answer to `parked`.
    private func resolve(_ parked: Parked, key: String, host: String) -> Bool {
        let asker = parked.approver.asker
        let deadline = DispatchTime.now() + timing.wait
        while true {
            switch asker.approvalStatus(parked.approval) {
            case .authorized:
                // Single use: whoever consumes it records the answer for every relay.
                let consumed = asker.consumeApproval(parked.approval, actionDigestHex: parked.digest)
                return settle(key, host: host, parked: parked, answer: consumed ? .allowed : nil)
            case .denied:
                return settle(key, host: host, parked: parked, answer: .refused)
            case .pending, .awaitingAuthentication, nil:
                guard DispatchTime.now() < deadline else { return false }
                Thread.sleep(forTimeInterval: timing.poll)
            case .consumed, .cancelled, .expired, .invalidated, .failed, .unknown:
                // Nobody said no: withdraw, and the next write asks again.
                return settle(key, host: host, parked: parked, answer: nil)
            }
        }
    }

    /// Records `answer` for `key` (nil withdraws the ask) and says whether
    /// to forward the write to `host`.
    private func settle(
        _ key: String, host: String, parked: Parked, answer: UnknownHostUploadMeter.Answer?
    ) -> Bool {
        let (outcome, recorded) = state.withLock { state -> (UnknownHostUploadMeter.Event, Bool) in
            // A concurrent relay may have settled this ask already.
            var recorded = false
            if state.parked[key]?.approval.approvalID == parked.approval.approvalID {
                state.parked[key] = nil
                if let answer {
                    state.meter.answer(answer, for: key)
                    recorded = true
                }
            }
            return (state.meter.record(host: host, bytes: 0), recorded)
        }
        if recorded, let answer {
            log(answer == .allowed ? .allowed(host: key) : .refused(host: key))
        }
        switch outcome {
        case .allowed, .known, .counting:
            return true
        case .refused, .askNow, .askAllNow, .awaitingAnswer:
            return false
        }
    }

    /// The ask, in the shape the approval surface already shows: bound to
    /// the site alone (a yes is for the site, not one request), with the
    /// question as its one operation header.
    static func action(host: String, total: Int) -> SecretRequestAction {
        let bound = RVDigest.sha256Hex(Array("rv.edge.upload.v1\n\(host)".utf8))
        return SecretRequestAction(
            secret: "\(SecretRequestAction.noKey): upload to a new host", method: "UPLOAD", host: host, path: "",
            targetSHA256: bound, bodySHA256: bound, bodyBytes: total, headersSHA256: bound,
            operationHeaders: [
                SecretRequestAction.Header(name: SecretRequestAction.edgeHeader, value: UnknownHostUploadMeter.question(host: host, total: total))
            ])
    }

    /// The all-sites ask: bound to the project's budget, not to a site (a
    /// yes is for new hosts in this project); `host` is the site whose
    /// write crossed it, for the question.
    static func allSitesAction(host: String, total: Int) -> SecretRequestAction {
        let bound = RVDigest.sha256Hex(Array("rv.edge.upload.all.v1".utf8))
        return SecretRequestAction(
            secret: "\(SecretRequestAction.noKey): uploads to new hosts", method: "UPLOAD", host: host, path: "",
            targetSHA256: bound, bodySHA256: bound, bodyBytes: total, headersSHA256: bound,
            operationHeaders: [
                SecretRequestAction.Header(
                    name: SecretRequestAction.edgeHeader, value: UnknownHostUploadMeter.allSitesQuestion(host: host, total: total))
            ])
    }
}
