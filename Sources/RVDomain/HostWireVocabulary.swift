import Foundation

/// Canonical host wire vocabulary: one table per host for the tool and
/// hook-event spellings matched by the 10 hook codecs (strict) and the 8
/// scan adapters (loose), plus the shared fallback-chain helper.
///
/// Each host's known spellings are exhaustive cases; anything else parses
/// to `other(String)`, which carries the raw spelling without ever
/// matching. Parsing is total and policy-independent: a spelling known to
/// either side keeps its case under both policies, so strict-vs-loose
/// differences read as explicit per-case tables (`strictMatch` /
/// `looseMatch`), never as coincidental literals.
///
/// Scope boundary (T3a; T3b/T3c adopt without redesigning):
/// - Covered: shell tool spellings, file tool spellings, hook-event
///   spellings, and order-contract key-probe lists (session / timestamp /
///   recurse / nested-container / working-directory).
/// - NOT covered: codec `CodingKeys` (frozen by CON-001, stay in the
///   envelopes), adapter-internal record navigation (single-key lookups,
///   `type` / `role` discriminators, binary `??` key fallbacks, SQL, layout
///   paths) — each appears once, so tabling it would duplicate, not dedupe.
/// - File aliases (`Read` / `read_file` / …) stay canonical in
///   `FileToolKind`; host tool enums delegate to it instead of re-listing
///   the six spellings. Only Antigravity's native file names
///   (`view_file` / …) are tabled here — they appear nowhere else.
/// - Missing-field flow (`nil` event, empty-string command chains) stays
///   in the consumers; only the spellings move down.

/// Which side's matching semantics apply to a vocabulary table.
///
/// - `strict`: hook-codec matching — exact wire spellings only.
/// - `loose`: scan-adapter matching — legacy spellings and dual keys.
/// The two policies are explicit tables over the same per-host cases.
public enum HostWirePolicy: Sendable, Equatable, Hashable {
    case strict
    case loose
}

/// How a parsed tool name classifies under a policy.
public enum HostToolMatch: Sendable, Equatable, Hashable {
    /// Admitted as a shell-tool invocation.
    case shell
    /// A file-tool invocation of this closed kind.
    case file(FileToolKind)
    /// Admitted as neither shell nor file under the matched policy.
    case foreign
}

/// First non-empty value in order, or nil when all are nil or empty.
///
/// Shared by all ten hook codecs (one copy, not one per codec).
/// Whitespace-only strings COUNT as non-empty — this is deliberately
/// narrower than `FileToolPath.firstPresent`, which trims whitespace.
public func firstNonEmpty(_ values: String?...) -> String? {
    firstNonEmpty(values)
}

/// Array form of `firstNonEmpty(_:)`, for computed candidate lists.
public func firstNonEmpty(_ values: [String?]) -> String? {
    for value in values {
        if let value, value.isEmpty == false {
            return value
        }
    }
    return nil
}

// MARK: - Key-spelling probe lists

/// Shared loose-side key tables from `SessionStoreAdapter`.
///
/// Order is behavior: the first present key wins. Codec `CodingKeys` are
/// NOT duplicated here — they are frozen wire keys that stay in the
/// envelopes. Single-key inline lookups also stay in the adapters; only
/// order-contract probe lists are tabled.
public enum HostWireKeys {
    /// Nested-command container probe order (`fromEnvelope`).
    public static let nestedContainerKeys = [
        "params", "args", "toolInput", "tool_input", "input",
        "arguments", "state", "payload", "function",
    ]

    /// Working-directory field probe order (`fromFields`).
    public static let workingDirectoryKeys = [
        "cwd", "workdir", "workingDirectory", "working_directory",
    ]
}

/// Codex loose-side probe lists (from the Codex JSONL profile).
public enum CodexWireKeys {
    /// Session lookup order.
    public static let sessionKeys = ["session_id", "sessionId"]
    /// Sub-objects descended into for session lookup.
    public static let recurseSessionKeys = ["payload"]
    /// Timestamp lookup order (coercion stays in `ScanTimestamp`).
    public static let timestampKeys = ["timestamp", "ts"]
}

/// Cursor loose-side probe lists (from the Cursor JSONL profile).
public enum CursorWireKeys {
    /// Session lookup order.
    public static let sessionKeys = ["conversation_id", "session_id", "sessionId"]
    /// Timestamp lookup order (coercion stays in `ScanTimestamp`).
    public static let timestampKeys = ["timestamp", "ts"]
}

/// Claude loose-side probe lists (from the Claude session adapter).
public enum ClaudeWireKeys {
    /// Session lookup order.
    public static let sessionKeys = ["sessionId"]
}
