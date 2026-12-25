import Foundation
import RVFileStore
import RVIsolationCore

/// Host-side redemption audit event. Carries identities, digests and
/// outcomes only — never argv, secret environment, capabilities, or paths
/// beyond the already-reviewed working directory.
struct WorkspaceHostRedemptionAuditEvent: Sendable, Equatable, Codable {
    enum Kind: String, Sendable, Equatable, Codable {
        case commitRefused
        case duplicateCommit
        case redemptionLaunched
        case redemptionFailed
    }

    let kind: Kind
    let authorizationID: UUID
    let preparedID: UUID
    let workspace: UUID
    let host: UUID
    let generation: UUID
    let intentDigestHex: String
    let operationKind: String
    let runtime: UUID?
    let instance: UUID?
    let wall: Date
    let outcome: String
}

/// `workspace-redemptions.jsonl` in rv's config folder: one line for each
/// launch approval that reached the workspace host, whatever came of it.
enum WorkspaceHostRedemptionAudit {
    static func file(in configurationDirectory: URL) -> URL {
        configurationDirectory.appendingPathComponent("workspace-redemptions.jsonl", isDirectory: false)
    }

    /// The outcome is already decided, so a line that cannot be written is
    /// reported on stderr and changes nothing.
    @discardableResult
    static func append(
        _ event: WorkspaceHostRedemptionAuditEvent, to url: URL,
        diagnose: (String) -> Void = { StderrWriter.write(Data(($0 + "\n").utf8)) }
    ) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        do {
            try JSONLAppendLog.append(encoder.encode(event), to: url, sync: true)
            return true
        } catch {
            diagnose("rv.redemption: could not record \(event.kind.rawValue) in \(url.path): \(error)")
            return false
        }
    }
}
