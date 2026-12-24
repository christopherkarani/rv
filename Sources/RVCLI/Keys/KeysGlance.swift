import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVSecrets
import RVTheme

/// `rv keys` (v6b "Every key, at a glance"): one line per key rv keeps,
/// where it goes, who used it last, and the one thing that needs you.
/// Health comes from the calls the gateway already logs (`secret.use`), not
/// from a separate check: nothing is resolved, unlocked or sent, and no
/// value is ever read. A pure function of secrets.json, the audit rows and
/// the clock.
enum KeysGlance {
    /// What one key's calls say about it.
    enum State: String, Encodable, Equatable {
        /// Its last call went through.
        case working
        /// No call in the audit window.
        case unused
        /// The upstream answered its last call with 401 or 403.
        case rejected
        /// A call its rules refused, which the rules still refuse.
        case needsRule
        case expired
        /// Expires within a week.
        case expiresSoon

        var glyph: CommandVocabulary.Glyph {
            switch self {
            case .working, .unused: .done
            case .needsRule, .expiresSoon: .watched
            case .rejected, .expired: .stopped
            }
        }

        var needsYou: Bool { glyph != .done }
    }

    struct Row: Encodable, Equatable {
        var name: String
        /// `openai` for api.openai.com.
        var provider: String
        /// The host the gateway sends it to; nil for environment delivery.
        var sendsTo: String?
        var state: State
        /// ISO 8601.
        var lastUsed: String?
        /// The agent or `rv run` command that used it last, when the audit says.
        var lastUsedBy: String?
        var callsLast7Days: Int
        var upstreamStatus: Int?
        /// The refused call, `POST /graphql`, for `needsRule`.
        var refused: String?
        var expires: String?
        /// The command that fixes it, ready to copy.
        var next: String?

        /// Not encoded: the text line's middle.
        fileprivate var lastUsedAt: Date?

        enum CodingKeys: String, CodingKey {
            case name, provider, sendsTo, state, lastUsed, lastUsedBy, callsLast7Days, upstreamStatus, refused,
                expires, next
        }
    }

    struct Report: Encodable, Equatable {
        var keys: [Row]
        var needsYou: Int
        var next: String
    }

    /// How far back `rv keys` reads the audit trail.
    static let window: TimeInterval = 30 * 86_400
    static let callWindow: TimeInterval = 7 * 86_400
    /// A refused call older than this no longer needs you.
    static let refusalWindow: TimeInterval = 86_400

    static func report(_ secrets: [SecretDefinition], events: [AuditEvent], now: Date) -> Report {
        let uses = events.filter { $0.kind == .secretUse }
        var labels: [String: String] = [:]
        for event in uses where event.detail["event"] == "staged" {
            guard let runtime = event.runtime, let label = event.agent ?? event.detail["command"] else { continue }
            labels[runtime] = label
        }
        let calls = uses.filter(isCall)
        let rows = secrets.map { row($0, calls: calls, labels: labels, now: now) }
        let needing = rows.filter { $0.state.needsYou }
        let first = needing.first { $0.state.glyph == .stopped } ?? needing.first
        return Report(keys: rows, needsYou: needing.count, next: first?.next ?? fallbackNext(secrets))
    }

    /// A completed call through the gateway (forward records precede it).
    static func isCall(_ event: AuditEvent) -> Bool {
        event.detail["event"] == "request"
    }

    static func row(_ secret: SecretDefinition, calls all: [AuditEvent], labels: [String: String], now: Date) -> Row {
        let calls = all.filter { $0.subject == secret.name }.sorted { $0.time < $1.time }
        let sendsTo: String?
        var basePath = ""
        var allow: [GatewayAllowance] = []
        switch secret.delivery {
        case .gateway(let binding):
            sendsTo = binding.upstream.host
            basePath = binding.upstream.path
            allow = binding.allow
        case .awsSigV4(let binding):
            sendsTo = binding.upstream.host
            basePath = binding.upstream.path
            allow = binding.allow
        case .environment:
            sendsTo = nil
        }
        let provider: String
        if case .awsSigV4 = secret.delivery {
            provider = "aws"
        } else {
            provider = sendsTo.map(providerWord) ?? "environment"
        }
        let last = calls.last
        var row = Row(
            name: secret.name, provider: provider, sendsTo: sendsTo, state: last == nil ? .unused : .working,
            lastUsed: last.map { iso($0.time) }, lastUsedBy: last.flatMap { $0.runtime.flatMap { labels[$0] } },
            callsLast7Days: calls.filter { now.timeIntervalSince($0.time) <= callWindow }.count,
            upstreamStatus: last.flatMap { $0.detail["upstreamStatus"].flatMap { Int($0) } },
            refused: nil, expires: secret.expires.map(SecretExpiry.text), next: nil, lastUsedAt: last?.time)
        let name = DisplayedText.field(secret.name)
        let add = "\(CommandVocabulary.Alias.secretsAdd.invocation) \(name)"
        if let expires = secret.expires, expires <= now {
            row.state = .expired
            row.next = "\(add) --expires DATE"
            return row
        }
        if let last, last.decision == .allowed, let status = row.upstreamStatus, status == 401 || status == 403 {
            row.state = .rejected
            row.next = add
            return row
        }
        if let refused = stillRefused(calls, allow: allow, basePath: basePath, secret: secret.name, now: now) {
            row.state = .needsRule
            row.refused = refused.rule
            if refused.by != nil { row.lastUsedBy = refused.by.flatMap { labels[$0] } }
            row.next = "\(CommandVocabulary.Command.secrets.invocation) edit \(name) --allow \(SecretsEditRun.quoted(refused.rule))"
            return row
        }
        if let expires = secret.expires, expires.timeIntervalSince(now) < SecretsRun.expiryWarningWindow {
            row.state = .expiresSoon
            row.next = "\(add) --expires DATE"
        }
        return row
    }

    /// The newest call the rules refused in the last day, when today's rules
    /// still refuse it: `POST /graphql`, and the runtime that tried.
    static func stillRefused(
        _ calls: [AuditEvent], allow: [GatewayAllowance], basePath: String, secret: String, now: Date
    ) -> (rule: String, by: String?)? {
        guard let refused = calls.last(where: {
            $0.detail["refusal"] == "outsideAllowRules" && now.timeIntervalSince($0.time) <= refusalWindow
        }), let method = refused.detail["method"], let recorded = refused.detail["path"] else { return nil }
        // The agent chose the method and path. A `*` would turn its request into
        // a wildcard rule on the owner's fix line (`DELETE /s/NAME/**` →
        // `--allow "DELETE /**"`), so only a plain method and a literal path are offered.
        guard recorded.contains("*") == false, method.isEmpty == false,
            method.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) })
        else { return nil }
        // The gateway records `/s/NAME/rest`; the rules match the upstream's path plus `rest`.
        let route = "/s/\(secret)"
        let rest = recorded.hasPrefix(route) ? String(recorded.dropFirst(route.count)) : recorded
        let base = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
        let path = base + (rest.isEmpty ? "/" : rest)
        guard GatewayAllowance.admits(allow, method: method, path: path) == false else { return nil }
        let rule = "\(method) \(path)"
        guard GatewayAllowance(rule) != nil else { return nil }
        return (rule, refused.runtime)
    }

    /// `openai` for `api.openai.com`: the name left of the top-level domain.
    static func providerWord(_ host: String) -> String {
        let labels = host.split(separator: ".")
        return labels.count >= 2 ? String(labels[labels.count - 2]) : host
    }

    static func fallbackNext(_ secrets: [SecretDefinition]) -> String {
        // rv ink: the next step is an everyday word. With keys kept, the
        // next thing is an agent that uses them without seeing them.
        if secrets.isEmpty { return "\(CommandVocabulary.program) \(CommandVocabulary.Alias.keysAdd.rawValue)" }
        #if os(macOS)
        return CommandVocabulary.Command.claude.invocation
        #else
        return "\(CommandVocabulary.program) \(CommandVocabulary.Alias.keysAdd.rawValue)"
        #endif
    }

    static func iso(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    // MARK: Text

    /// The one look (bolder, 2026-12-20), `vercel env ls` shaped:
    ///
    ///      rv   keys                          4 keys kept by rv · 1 needs you
    ///
    ///         Name               Provider   Last used
    ///       ✓ OPENAI_API_KEY   openai     claude · 2m ago · 41 calls
    ///       ✕ STRIPE_KEY       stripe     rejected (401) · rotated?
    ///
    ///     > Fix it: rv keys add STRIPE_KEY
    static func text(
        _ report: Report, now: Date, palette: Palette = colorOffPalette, seconds: Double? = nil, width: Int = 80
    ) -> String {
        let ink = Ink(palette)
        let took = Ink.worthTiming(seconds).map { " " + $0 } ?? ""
        let word = CommandVocabulary.Command.keys.rawValue
        guard report.keys.isEmpty == false else {
            return [ink.header(word, right: "no keys" + took, width: width), "",
                    ink.hint("No keys yet. Copy one, then:", command: report.next)].joined(separator: "\n") + "\n"
        }
        var header = "\(KeysScreen.count(report.keys.count, "key")) kept by rv"
        if report.needsYou > 0 { header += " · \(report.needsYou) \(report.needsYou == 1 ? "needs" : "need") you" }
        let nameWidth = max(4, report.keys.map { DisplayedText.field($0.name).count }.max() ?? 0)
        let providerWidth = max(8, report.keys.map { DisplayedText.field($0.provider).count }.max() ?? 0)
        let titles = "  " + ink.detail(
            "  " + "Name".padding(toLength: nameWidth + 2, withPad: " ", startingAt: 0)
                + "Provider".padding(toLength: providerWidth + 2, withPad: " ", startingAt: 0) + "Last used")
        let lines = report.keys.map { row in
            "  \(glyph(row.state.glyph, ink)) "
                + DisplayedText.field(row.name).padding(toLength: nameWidth + 2, withPad: " ", startingAt: 0)
                + DisplayedText.field(row.provider).padding(toLength: providerWidth + 2, withPad: " ", startingAt: 0)
                + paintDetail(row, now: now, ink: ink)
        }
        let lead = report.needsYou > 0 ? "Fix it:" : "Next:"
        return ([ink.header(word, right: header + took, width: width), "", titles] + lines
            + ["", ink.hint(lead, command: report.next)])
            .joined(separator: "\n") + "\n"
    }

    private static func glyph(_ glyph: CommandVocabulary.Glyph, _ ink: Ink) -> String {
        switch glyph {
        case .done: ink.done
        case .stopped: ink.stopped
        case .watched: ink.watched
        default: glyph.rawValue
        }
    }

    /// The detail grey, a rejection red.
    private static func paintDetail(_ row: Row, now: Date, ink: Ink) -> String {
        let text = detail(row, now: now)
        return row.state == .rejected || row.state == .expired ? ink.bad(text) : ink.detail(text)
    }

    /// The line after the provider: who and when, or what needs you.
    static func detail(_ row: Row, now: Date) -> String {
        let who = row.lastUsedBy.map(DisplayedText.field)
        switch row.state {
        case .rejected:
            return "rejected (\(row.upstreamStatus ?? 0))" + (row.upstreamStatus == 401 ? " · rotated?" : "")
        case .needsRule:
            return [who, "needs \(DisplayedText.field(row.refused ?? ""))"].compactMap { $0 }.joined(separator: " ")
        case .expired:
            return "expired \(row.expires ?? "")"
        case .unused, .working, .expiresSoon:
            var parts: [String] = []
            if let at = row.lastUsedAt {
                parts.append([who, ago(at, now: now)].compactMap { $0 }.joined(separator: " · "))
                if row.callsLast7Days > 1 { parts.append("\(row.callsLast7Days) calls") }
            } else {
                parts.append("no calls yet")
            }
            if row.state == .expiresSoon { parts.append("expires \(row.expires ?? "")") }
            return parts.joined(separator: " · ")
        }
    }

    /// `just now`, `2m ago`, `1h ago`, `3d ago`.
    static func ago(_ date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "just now" }
        if seconds < 3_600 { return "\(seconds / 60)m ago" }
        if seconds < 86_400 { return "\(seconds / 3_600)h ago" }
        return "\(seconds / 86_400)d ago"
    }
}
