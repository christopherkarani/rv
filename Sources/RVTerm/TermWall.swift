import Foundation
import RVHistory

/// One thing that crossed the box wall: a site reached, a key used through
/// rv's gateway, a GitHub call, an upload stopped. Repeats fold into one
/// line that counts (`×14`), so a busy run stays readable.
public struct TermWallLine: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case net
        case key
        case gh
        case upload
    }

    public enum Verdict: Equatable, Sendable {
        /// ✓ It went through.
        case ran
        /// ◐ It went through, and rv logged it (keeping a way back where it can).
        case wouldStop
        /// ✕ rv stopped it.
        case stopped
        /// ✕ It didn't go through, and not on a rule of rv's: a sign-in at
        /// rv's proxy or the connection itself failed. Never "stopped".
        case failed
    }

    /// The runtime it belongs to, else its workspace session (an upload
    /// row names only the workspace). Lowercased.
    public var owner: String
    /// The newest time it happened.
    public var time: Date
    public var kind: Kind
    public var verdict: Verdict
    /// Shown bright: the host, the key's name, `GET /repos/…`.
    public var subject: String
    /// Shown grey after the subject: `→ api.openai.com`, `upload stopped`.
    public var note: String?
    /// Shown grey at the right: `200`, `first call`, `18 KB`.
    public var detail: String?
    /// How many times it happened.
    public var count: Int
    /// Lines with the same key fold into one; nil never folds.
    public var foldKey: String?

    public init(
        owner: String, time: Date, kind: Kind, verdict: Verdict = .ran, subject: String, note: String? = nil,
        detail: String? = nil, count: Int = 1, foldKey: String? = nil
    ) {
        self.owner = owner.lowercased()
        self.time = time
        self.kind = kind
        self.verdict = verdict
        self.subject = subject
        self.note = note
        self.detail = detail
        self.count = count
        self.foldKey = foldKey
    }
}

/// Audit events, read as wall lines. Only rows rv wrote for a contained
/// runtime or workspace count; a host agent's rows stay in Stream. An
/// egress denial names neither (rv's denial log has no ids): it is kept
/// under no box, never guessed onto one.
public enum TermWall {
    /// The secret rv's GitHub relay uses for `gh` in the box.
    public static let githubSecret = "RV_GH_GITHUB"

    /// A key line's subject when the gateway couldn't tell which key.
    static let unknownKey = "a key rv doesn't hold"

    /// Why rv's key relay refused, in words (`GatewayRefusal` codes).
    static func refusal(_ code: String?) -> String {
        switch code {
        case "unknownPlaceholder", "foreignPlaceholder": "not one of your keys"
        case "noPlaceholder": "no key in the request"
        case "unknownRoute": "a site rv doesn't relay"
        case "outsideAllowRules": "outside what the key may call"
        case "surfaceNotAllowed", "repeatedPlaceholder", "encodedPlaceholder", "unsafeValue": "key in the wrong place"
        default: "refused"
        }
    }

    /// What went wrong, in words, for a proxy denial that is no rule of
    /// rv's (`egress-denials.jsonl` reasons); nil for a stop.
    static func failure(_ reason: String?) -> String? {
        switch reason {
        case "dns-failed": "no address for"
        case "dial-failed": "can't reach"
        case "outer-proxy-refused": "this machine's proxy refused"
        case "malformed", "header-too-large": "bad request to"
        case "too-many-connections": "too many connections for"
        default: nil
        }
    }

    public static func line(_ event: AuditEvent) -> TermWallLine? {
        let owner = (event.runtime ?? event.workspace ?? "").lowercased()
        // An untagged denial counts only from rv's proxy denial log, never
        // from an MCP server's sandbox.
        guard !owner.isEmpty || (event.kind == .egressDenied && event.source.hasPrefix("egress-denials")) else {
            return nil
        }
        let runtime = owner
        let denied = event.decision == .denied
        let subject = TermText.clean(event.subject)
        switch event.kind {
        case .egressAllowed:
            return TermWallLine(owner: runtime, time: event.time, kind: .net, subject: subject,
                                detail: "first call", foldKey: "net:\(subject)")
        case .egressDenied:
            // git's first request carries no login, and parallel fetches
            // send several at once; rv's proxy logs no request id or later
            // success to tell a refused login apart. A box holds only rv's
            // own login, so these stay in rv log, not here.
            if event.reason == "denied-credential" { return nil }
            // A failed connection is not rv stopping anything.
            if let failure = failure(event.reason) {
                return TermWallLine(owner: runtime, time: event.time, kind: .net, verdict: .failed, subject: subject,
                                    note: failure, foldKey: "failed:\(subject)")
            }
            return TermWallLine(owner: runtime, time: event.time, kind: .net, verdict: .stopped, subject: subject,
                                note: "stopped")
        case .egressObserved:
            return TermWallLine(owner: runtime, time: event.time, kind: .net, verdict: .wouldStop, subject: subject,
                                note: "logged", foldKey: "observed:\(subject)")
        case .egressUpload:
            guard denied else { return nil }
            return TermWallLine(owner: runtime, time: event.time, kind: .upload, verdict: .stopped, subject: subject,
                                note: "upload stopped", detail: event.detail["bytes"].flatMap(Int.init).map(bytes))
        case .secretUse:
            guard event.detail["event"] != "refresh", event.detail["stage"] != "forward",
                event.detail["event"] != "forward"
            else { return nil }
            let status = event.detail["upstreamStatus"] ?? event.detail["status"]
            if event.subject == githubSecret {
                let method = event.detail["method"] ?? "GET"
                let path = TermText.clean(event.detail["path"] ?? "/")
                return TermWallLine(owner: runtime, time: event.time, kind: .gh, verdict: denied ? .stopped : .ran,
                                    subject: "\(method) \(path)", note: denied ? "stopped" : nil,
                                    detail: denied ? nil : status, foldKey: denied ? nil : "gh:\(method) \(path)")
            }
            let upstream = event.detail["upstream"].map { "→ \(TermText.clean($0))" }
            // The gateway names a placeholder it couldn't match "unknown".
            let key = event.subject == "unknown" ? unknownKey : subject
            if denied, event.detail["refusal"] == "malformed" || event.detail["refusal"] == "tooLarge" {
                // Not a request rv could read (21 Dec: a connection check on
                // the relay's port as keys were staged, method and path "?"):
                // no key was asked for. Nothing to show unless it was a call.
                guard let method = event.detail["method"], method != "?" else { return nil }
                return TermWallLine(owner: runtime, time: event.time, kind: .key, verdict: .failed, subject: key,
                                    note: "a request rv's key relay couldn't read", detail: "failed, not stopped")
            }
            if denied {
                // Where it was going: the site, else the call itself.
                let call = [event.detail["method"], event.detail["path"]].compactMap { $0 }.joined(separator: " ")
                let site = event.detail["upstream"].map(TermText.clean) ?? (call.isEmpty ? nil : TermText.clean(call))
                return TermWallLine(owner: runtime, time: event.time, kind: .key, verdict: .stopped, subject: key,
                                    note: site, detail: refusal(event.detail["refusal"]))
            }
            return TermWallLine(owner: runtime, time: event.time, kind: .key, verdict: .ran,
                                subject: key, note: upstream, detail: status, foldKey: "key:\(subject)")
        case .secretMisuse:
            return TermWallLine(owner: runtime, time: event.time, kind: .key, verdict: .stopped, subject: subject,
                                detail: refusal(event.detail["refusal"]))
        default:
            return nil
        }
    }

    /// `18 KB`.
    static func bytes(_ count: Int) -> String {
        if count < 1_024 { return "\(count) B" }
        if count < 1_048_576 { return "\(count / 1_024) KB" }
        return "\(count / 1_048_576) MB"
    }
}

/// Wall lines per owner, folded and bounded.
public struct TermWallStore: Equatable, Sendable {
    /// Lines kept per owner.
    public static let limit = 400
    public private(set) var byOwner: [String: [TermWallLine]] = [:]

    public init() {}

    public mutating func add(_ line: TermWallLine) {
        var lines = byOwner[line.owner] ?? []
        if let key = line.foldKey, let index = lines.lastIndex(where: { $0.foldKey == key }) {
            var folded = lines.remove(at: index)
            folded.count += line.count
            folded.time = max(folded.time, line.time)
            if line.kind != .net { folded.detail = line.detail ?? folded.detail }
            lines.append(folded)
        } else {
            lines.append(line)
        }
        lines.sort { $0.time < $1.time }
        if lines.count > Self.limit { lines.removeFirst(lines.count - Self.limit) }
        byOwner[line.owner] = lines
    }

    public func lines(for owner: String) -> [TermWallLine] {
        byOwner[owner.lowercased()] ?? []
    }
}

/// Text from records, made safe for a terminal cell: no control
/// characters, no escapes.
public enum TermText {
    public static func clean(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format ? " " : $0
        }))
    }
}
