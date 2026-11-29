import Foundation

/// What pressing `a` or `d` on one request does. rv term never decides
/// anything itself: either it runs the rv command a person would type for
/// it (that command's own owner check decides), or it shows the line to
/// type, or there is nothing to do in rv.
public enum TermAnswer: Equatable, Sendable {
    /// rv term runs this rv command on the owner's terminal, the same one
    /// the person could type ("rv proposals approve p-21"), and the
    /// command's owner check decides.
    case run(String)
    /// rv term cannot answer this one: say what to do. `command`, when
    /// there is one, is the exact command to type, shown last.
    case tell(String, command: String? = nil)
    /// Nothing for rv to do (the command stays stopped): the card leaves
    /// this screen with this line. Nothing is written anywhere.
    case leave(String)
}

/// `a` or `d`.
public enum TermDecision: Equatable, Sendable {
    case allow
    case deny
}

/// A request rv term asks its command to carry out: run `command` for the
/// ask `askID`. The reducer only names it; the command runs it.
public struct TermRequest: Equatable, Sendable {
    public var askID: String
    public var decision: TermDecision
    public var command: String

    public init(askID: String, decision: TermDecision, command: String) {
        self.askID = askID
        self.decision = decision
        self.command = command
    }
}

/// Whether Glance may offer to start guarding (C6).
///
/// Start guarding comes through the guard lane's `StartGuardingOffer`,
/// which is not wired in yet. Until it is, the `G` key only says it comes
/// next. While the judge is in shadow the offer stays closed: no card, no
/// hint, nothing that suggests guarding.
public enum TermGuardOffer: Equatable, Sendable {
    /// The judge is in shadow (the default): rv term offers nothing.
    case closed
    /// The judge is live: the card shows, and `G` says it comes next.
    case comesNext
}

extension TermState {
    /// How long a line that tells you what to type stays up.
    public static let instructionWindow: TimeInterval = 15

    /// The requests still waiting, oldest first, without the ones answered
    /// or left on this screen.
    public var waiting: [TermAsk] {
        asks.filter { !dismissed.contains($0.id) }.sorted { $0.since < $1.since }
    }

    /// The request rv term wants run, once; nil afterwards.
    public mutating func takeRequest() -> TermRequest? {
        defer { request = nil }
        return request
    }

    /// What came of a request the command ran. `ok` true: it was done
    /// and the card leaves. False: nothing changed and the card stays.
    public mutating func finish(_ done: TermRequest, ok: Bool, line: String) {
        if ok { dismissed.insert(done.askID) }
        message = TermMessage(text: (ok ? "✓ " : "✕ ") + line, at: now)
    }

    /// `a` / `d` on the first waiting request, from Glance or Needs you.
    mutating func answer(_ decision: TermDecision) {
        guard navigation.current != .stream, let ask = waiting.first else { return }
        switch decision == .allow ? ask.allow : ask.deny {
        case .run(let command):
            if canAnswer {
                request = TermRequest(askID: ask.id, decision: decision, command: command)
            } else {
                message = TermMessage(text: "Answer this at your own terminal", command: command, at: now,
                                      hold: Self.instructionWindow)
            }
        case .tell(let text, let command):
            message = TermMessage(text: text, command: command, at: now, hold: Self.instructionWindow)
        case .leave(let text):
            dismissed.insert(ask.id)
            message = TermMessage(text: text, at: now)
        }
    }

    /// `G`.
    mutating func startGuarding() {
        guard mode == .watching else { return }
        message = TermMessage(text: "Starting guarding from rv term comes next", at: now)
    }
}
