import Foundation
import RVDomain
import RVPolicy

/// One line in the Agent Instance journal: a description of what happened.
///
/// History never recreates live authority. Loading these records informs
/// operators and audit; only the live registry holds usable validity, and a
/// fresh registry starts empty no matter what the journal contains.
struct AgentInstanceJournalRecord: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Equatable, Sendable {
        /// A launch attempt was announced. The instance is not usable yet.
        case attempted
        /// The runtime established and the instance became active.
        case established
        /// Revocation began. New privileged use is already refused.
        case revoking
        /// The instance is inactive. `detail` carries the terminal outcome.
        case finished
    }

    var kind: Kind
    var instance: UUID
    var workspace: UUID
    var runtime: UUID
    var definition: String
    var revision: String
    var ownerUID: UInt32
    var assurance: String
    var recordedAt: Date
    /// Parent instance for a delegated child. Absent otherwise.
    var parent: UUID?
    /// Bounded terminal vocabulary (`revoked:<reason>`, `refused:<stage>`).
    /// Absent on lines that carry no outcome.
    var detail: String?
}

/// Append-only Agent Instance history. Not the denial ledger.
typealias AgentInstanceJournal = RecordJournal<AgentInstanceJournalRecord>
/// Where the Agent Instance history is appended and read.
typealias AgentInstanceJournalStore = RecordJournalStore<AgentInstanceJournalRecord>

extension RecordJournalStore<AgentInstanceJournalRecord> {
    static let production = file(AgentInstanceJournal.productionURL())
}

extension RecordJournal<AgentInstanceJournalRecord> {
    /// `$HOME/.config/rv/agent-instances.jsonl`. Ignores `XDG_CONFIG_HOME`.
    static func productionURL() -> URL? {
        HomeDirectory.processConfigDirectory()?
            .appendingPathComponent("agent-instances.jsonl", isDirectory: false)
    }
}
