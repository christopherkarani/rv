import Foundation
import RVDomain

/// Bounds for the workspace attach protocol. A local client cannot raise them.
///
/// Launch arguments fit real developer command lines: a single `sh -c`
/// script, compiler invocation, or test-runner filter may use up to
/// `maxArgumentBytes` bytes, and a launch may carry up to `maxArguments`
/// of them, as long as the whole frame stays within `maxBodyBytes`.
/// Anything larger fails before send as `requestTooLarge`, never as an
/// opaque host rejection.
public enum WorkspaceControlLimits {
    public static let version = 1
    public static let name = "rv.workspace.v1"
    public static let maxBodyBytes = 65_536
    public static let maxExecutableBytes = 1_024
    public static let maxArgumentBytes = 8_192
    public static let maxArguments = 64
    public static let maxResourceProfileIDBytes = 64
    public static let maxRuntimes = 64
    public static let maxProjectBytes = 1_024
    public static let maxErrorBytes = 64
    /// Bounded operator-legible denial detail. Carries names from the
    /// operator's own policy file (link names, credential destinations) and,
    /// for `publishRejected`, the retained image path the operator needs to
    /// recover their work. Never internal error text.
    public static let maxDetailBytes = 256
    public static let maxHookBytes = 32
    public static let maxOperationBytes = 64
    public static let maxFeatures = 32
    public static let maxFeatureBytes = 64
    public static let maxConnections = 32
    public static let describeTimeoutSeconds: TimeInterval = 5
    public static let launchTimeoutSeconds: TimeInterval = 60
    public static let closeTimeoutSeconds: TimeInterval = 120
    public static let connectTimeoutSeconds: TimeInterval = 3
}

/// Closed set of attach-protocol failures. No internal Swift error text;
/// the optional `detail` field carries only policy-authored names.
public enum WorkspaceControlCode: String, Error, Sendable, Equatable, Codable {
    case workspaceClosing
    case workspaceClosed
    case runtimeNotFound
    case invalidRequest
    /// The operation is reserved for the prepare→permit→redeem ceremony
    /// and never executes directly. Scoped operator permits are not
    /// issued yet, so this denial is currently unconditional.
    case requiresOperatorPermit
    case resourceProfileUnavailable
    case resourceStagingFailed
    case incompatibleProtocol
    case unauthorizedClient
    case recoveryRequired
    case childTeardownFailed
    case runtimeLimit
    /// Close did not publish. The `detail` is the path of the retained disk
    /// image, then `workspacePublishRejectedSeparator` and the reason.
    case publishRejected
    case terminalUnavailable
    case terminalBusy
    case terminalLimit
    case terminalPrefixCommitted
}

public enum WorkspaceControlOp: String, Sendable, Equatable {
    case hello
    case capabilities
    case ping
    case describeWorkspace
    case listRuntimes
    case launchRuntime
    case launchAgentRuntime
    case launchCustomRuntime
    case ensureTerminalRuntime
    case cancelRuntime
    case closeWorkspace
    case detach
    case workspaceClosed
    case subscribeTerminal
    case unsubscribeTerminal
    case terminalInput
    case acquireTerminalInput
    case releaseTerminalInput
    case resizeTerminal
    case terminalReplayBegin
    case terminalReplay
    case terminalReplayEnd
    case terminalOutput
    case terminalInputOwner
    case terminalWindow
    case runtimeExited
    case terminalOverflow
}

enum WorkspaceControlFeature {
    static let ensureTerminalRuntime = "ensureTerminalRuntime"
    static let identityAgentLaunchV1 = "identityAgentLaunchV1"
    /// Resize requests are accepted only from the connection holding input.
    static let resizeLeaseAuthority = "resizeLeaseAuthority"
    static let runtimeResourceProfilesV1 = "runtimeResourceProfilesV1"
    static let terminalReplayBatchesV1 = "terminalReplayBatchesV1"
    /// `launchRuntime` accepts `microvm`: run the command in a Linux micro-VM.
    static let microVMLaunchV1 = "microVMLaunchV1"
    /// `launchRuntime` accepts `agentCage`: run the command in the lighter
    /// box of a Linux machine.
    static let agentCageLaunchV1 = "agentCageLaunchV1"
    /// `launchRuntime` accepts `timeout`: a wall-clock deadline in seconds.
    static let runtimeTimeoutV1 = "runtimeTimeoutV1"
    /// A subscriber opts in by naming this feature in its subscribe request.
    /// The host sends `terminalWindow` only to opted-in subscribers, so an
    /// older client (whose reader fails closed on unknown ops) never sees it.
    static let terminalWindowNoticesV1 = "terminalWindowNoticesV1"
    /// A subscriber opts in by naming this feature in its subscribe
    /// request; only then does `runtimeExited` carry `timedOutAfter`,
    /// because an older client refuses a frame with an unknown key.
    static let runtimeExitReasonV1 = "runtimeExitReasonV1"
}

/// One runtime as a control client may see it.
public struct WorkspaceRuntimeReport: Sendable, Equatable {
    public var runtime: UUID
    public var hook: String?
    public var running: Bool
    /// The runtime has a host-owned PTY. File descriptors stay on the host.
    public var terminal: Bool
    public var rows: Int?
    public var columns: Int?
    /// Some attached client currently holds terminal input.
    public var inputOwner: Bool
    /// True when this request created the runtime instead of reusing one.
    public var created: Bool

    public init(
        runtime: UUID,
        hook: String?,
        running: Bool,
        terminal: Bool = false,
        rows: Int? = nil,
        columns: Int? = nil,
        inputOwner: Bool = false,
        created: Bool = false
    ) {
        self.runtime = runtime
        self.hook = hook
        self.running = running
        self.terminal = terminal
        self.rows = rows
        self.columns = columns
        self.inputOwner = inputOwner
        self.created = created
    }
}

struct WorkspaceRuntimeFact: Sendable, Equatable {
    var id: UUID
    var hookHost: String?
    var running: Bool
    var terminal: Bool
    var rows: Int?, columns: Int?
    var inputOwner: Bool
    var backend: RuntimeIsolationBackend? = nil, established = false, subscribed = false  // for WorkspaceHostSelfEnd
}

struct WorkspaceOwnerCredential: Sendable, Equatable {
    var token: UUID
    var lockPath: String
    var lockDevice: UInt64
    var lockInode: UInt64
}

/// Validated decode of a client→server frame.
enum WorkspaceControlRequestDecode: Sendable, Equatable {
    case frame(WorkspaceControlRequestFrame)
    case incompatible
    case invalid
}

/// Validated decode of a server→client frame.
enum WorkspaceControlResponseDecode: Sendable, Equatable {
    case frame(WorkspaceControlResponseFrame)
    case incompatible
    case invalid
}

/// `io` omitted or `discard` drops the runtime's output. `terminal` keeps a
/// host PTY. Any other value, or a size outside 1...512, fails closed.
func workspaceLaunchIO(
    io: String?,
    rows: Int?,
    columns: Int?
) -> Result<IsolatedIO, WorkspaceControlCode> {
    switch io {
    case nil, "discard":
        guard rows == nil, columns == nil else {
            return .failure(.invalidRequest)
        }
        return .success(.discard)
    case "terminal":
        guard let rows, let columns, TerminalStreamLimits.accepts(rows: rows, columns: columns) else {
            return .failure(.invalidRequest)
        }
        return .success(.pseudoTerminal(rows: rows, columns: columns))
    default:
        return .failure(.invalidRequest)
    }
}

/// The one wire codec: every control frame crosses this seam exactly once in
/// each direction. A payload struct's fields are the wire keys, so a wire
/// field is spelled in its payload and in `WorkspaceControlEnvelope`, nowhere
/// else.
enum WorkspaceControlCodec {
    static func decodeRequest(_ data: Data) -> WorkspaceControlRequestDecode {
        switch decode(WorkspaceControlRequestFrame.self, data) {
        case .success(let frame): .frame(frame)
        case .failure(.incompatible): .incompatible
        case .failure(.invalid): .invalid
        }
    }

    static func decodeResponse(_ data: Data) -> WorkspaceControlResponseDecode {
        switch decode(WorkspaceControlResponseFrame.self, data) {
        case .success(let frame): .frame(frame)
        case .failure(.incompatible): .incompatible
        case .failure(.invalid): .invalid
        }
    }

    private static func decode<Frame: Decodable>(
        _ type: Frame.Type, _ data: Data
    ) -> Result<Frame, WorkspaceControlEnvelope.Refusal> {
        guard data.isEmpty == false, data.count <= WorkspaceControlLimits.maxBodyBytes else {
            return .failure(.invalid)
        }
        do {
            return .success(try JSONDecoder().decode(type, from: data))
        } catch let refusal as WorkspaceControlEnvelope.Refusal {
            return .failure(refusal)
        } catch {
            return .failure(.invalid)
        }
    }

    /// Encode stays deliberately narrower than decode validation: the
    /// launch-shape fits plus the body cap. A peer decodes strictly, so an
    /// out-of-limit frame built in-process is refused there.
    static func encodeRequest(_ frame: WorkspaceControlRequestFrame) -> Data? {
        frame.payload.launchShapeFits ? encode(frame) : nil
    }

    static func encodeResponse(_ frame: WorkspaceControlResponseFrame) -> Data? {
        encode(frame)
    }

    private static func encode(_ frame: some Encodable) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(frame), data.count <= WorkspaceControlLimits.maxBodyBytes else {
            return nil
        }
        return data
    }

    /// Size preflight for a launch, before encode. NUL content is not
    /// checked here; the host still refuses it as `invalidRequest`.
    static func launchFits(executable: String, arguments: [String]) -> Bool {
        executable.utf8.count <= WorkspaceControlLimits.maxExecutableBytes
            && arguments.count <= WorkspaceControlLimits.maxArguments
            && arguments.allSatisfy({ $0.utf8.count <= WorkspaceControlLimits.maxArgumentBytes })
    }

    static func headerCount(_ header: Data) -> Result<Int, WorkspaceControlCode> {
        guard header.count == 4 else { return .failure(.invalidRequest) }
        let declared = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        guard declared > 0, declared <= UInt32(WorkspaceControlLimits.maxBodyBytes) else {
            return .failure(.invalidRequest)
        }
        return .success(Int(declared))
    }

    /// A launch deadline lies in the policy's own range.
    static func timeoutFits(_ seconds: UInt64?) -> Bool {
        seconds.map(RuntimeProcessLimits.timeoutSecondsRange.contains) ?? true
    }

    static func agentDefinitionIDFits(_ id: String?) -> Bool {
        id.map { AgentDefinitionID(validating: $0) != nil } ?? true
    }

    static func customDefinitionDigestFits(_ digest: String?) -> Bool {
        digest.map {
            $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        } ?? true
    }

    static func resourceProfileIDFits(_ id: String?) -> Bool {
        id.map {
            $0.isEmpty == false && $0.utf8.count <= WorkspaceControlLimits.maxResourceProfileIDBytes
                && $0.utf8.allSatisfy { byte in
                    (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                        || byte == 45 || byte == 46 || byte == 95
                }
        } ?? true
    }

    static func argumentsFit(_ values: [String]?) -> Bool {
        fits(values, count: WorkspaceControlLimits.maxArguments, bytes: WorkspaceControlLimits.maxArgumentBytes)
    }

    static func fits(_ value: String?, _ limit: Int) -> Bool {
        value.map { $0.utf8.count <= limit && $0.contains("\0") == false } ?? true
    }

    static func fits(_ values: [String]?, count: Int, bytes: Int) -> Bool {
        values.map { $0.count <= count && $0.allSatisfy { fits($0, bytes) } } ?? true
    }

    static func within<Value: Comparable>(_ value: Value?, _ range: ClosedRange<Value>) -> Bool {
        value.map(range.contains) ?? true
    }
}

/// Every key any frame may carry, with its type and limit, whatever the op.
/// Unknown keys and unknown versions fail closed. Properties are the wire keys.
private struct WorkspaceControlEnvelope: Decodable {
    enum Refusal: Error { case incompatible, invalid }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case v, id, op, token, executable, arguments, resourceProfileID, agentDefinitionID, customDefinitionDigest
        case microvm, agentCage, runtime, hook, ok, error, detail, workspace, host, phase, project, runtimes, attached, running
        case io, rows, cols, sequence, batch, truncated, replayLength, bytes, exit, terminal, input, created
        case features, timeout, timedOutAfter
    }

    let v: Int, id: UUID?, op: String, token: UUID?
    let executable: String?, arguments: [String]?, resourceProfileID: String?
    let agentDefinitionID: String?, customDefinitionDigest: String?, microvm: MicroVMLaunchOptions?
    let agentCage: Bool?
    let runtime: UUID?, hook: String?, ok: Bool?, error: String?, detail: String?
    let workspace: UUID?, host: UUID?, phase: String?, project: String?
    let runtimes: [WorkspaceRuntimeReport]?, attached: Int?, running: Bool?
    let io: String?, rows: Int?, cols: Int?, sequence: Int64?, batch: UUID?
    let truncated: Bool?, replayLength: Int?, bytes: String?, exit: Int32?
    let terminal: Bool?, input: Bool?, created: Bool?, features: [String]?
    let timeout: UInt64?, timedOutAfter: UInt64?

    /// The one validation pass: key set, types, version, per-field limits.
    static func validated(_ decoder: Decoder) throws -> WorkspaceControlEnvelope {
        try requireKnownKeys(CodingKeys.self, in: decoder)
        let envelope = try WorkspaceControlEnvelope(from: decoder)
        guard envelope.v == WorkspaceControlLimits.version else { throw Refusal.incompatible }
        guard envelope.withinLimits else { throw Refusal.invalid }
        return envelope
    }

    /// A deadline or a wall on an op that does not carry one is refused, not
    /// dropped: neither may silently not apply.
    private var withinLimits: Bool {
        typealias Limits = WorkspaceControlLimits
        typealias Codec = WorkspaceControlCodec
        return Codec.fits(op, Limits.maxOperationBytes)
            && Codec.fits(executable, Limits.maxExecutableBytes)
            && Codec.argumentsFit(arguments)
            && Codec.resourceProfileIDFits(resourceProfileID)
            && Codec.agentDefinitionIDFits(agentDefinitionID)
            && Codec.customDefinitionDigestFits(customDefinitionDigest)
            && Codec.fits(hook, Limits.maxHookBytes)
            && Codec.fits(error, Limits.maxErrorBytes)
            && Codec.fits(detail, Limits.maxDetailBytes)
            && Codec.fits(phase, 32)
            && Codec.fits(project, Limits.maxProjectBytes)
            && Codec.fits(features, count: Limits.maxFeatures, bytes: Limits.maxFeatureBytes)
            && Codec.timeoutFits(timeout)
            && (timeout == nil || op == WorkspaceControlOp.launchRuntime.rawValue)
            && (agentCage == nil || op == WorkspaceControlOp.launchRuntime.rawValue)
            && Codec.timeoutFits(timedOutAfter)
            && (timedOutAfter == nil || op == WorkspaceControlOp.runtimeExited.rawValue)
            && Codec.within(attached, 0...Limits.maxConnections)
            && (io == nil || io == "discard" || io == "terminal")
            && Codec.within(rows, TerminalStreamLimits.minimumDimension...TerminalStreamLimits.maximumRows)
            && Codec.within(cols, TerminalStreamLimits.minimumDimension...TerminalStreamLimits.maximumColumns)
            && Codec.within(sequence, 0...Int64.max)
            && Codec.within(replayLength, 0...TerminalStreamLimits.replayBytes)
            && bytesFit
            && (runtimes ?? []).count <= Limits.maxRuntimes
            && (runtimes ?? []).allSatisfy { Codec.fits($0.hook, Limits.maxHookBytes) }
    }

    private var bytesFit: Bool {
        guard let bytes, bytes.isEmpty == false else { return true }
        return TerminalBytesCodec.decode(bytes, maximum: TerminalStreamLimits.maximumInputBytes) != nil
    }
}

private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// Refuses an object with a key `Keys` does not name.
private func requireKnownKeys<Keys: CodingKey & CaseIterable>(_ keys: Keys.Type, in decoder: Decoder) throws {
    let known = Set(Keys.allCases.map(\.stringValue))
    guard try decoder.container(keyedBy: AnyKey.self).allKeys.allSatisfy({ known.contains($0.stringValue) }) else {
        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown field"))
    }
}

extension WorkspaceControlRequestFrame: Codable {
    init(from decoder: Decoder) throws {
        let envelope = try WorkspaceControlEnvelope.validated(decoder)
        self.init(id: envelope.id, payload: try .init(operation: envelope.op, from: decoder))
    }

    func encode(to encoder: Encoder) throws {
        var wire = encoder.container(keyedBy: WorkspaceControlEnvelope.CodingKeys.self)
        try wire.encode(WorkspaceControlLimits.version, forKey: .v)
        try wire.encodeIfPresent(id, forKey: .id)
        try wire.encode(rawOperation, forKey: .op)
        try payload.entry?.fields.encode(to: encoder)
    }
}

extension WorkspaceControlResponseFrame: Codable {
    init(from decoder: Decoder) throws {
        let envelope = try WorkspaceControlEnvelope.validated(decoder)
        self.init(
            id: envelope.id, ok: envelope.ok, error: envelope.error, detail: envelope.detail,
            payload: try .init(operation: envelope.op, from: decoder))
    }

    func encode(to encoder: Encoder) throws {
        var wire = encoder.container(keyedBy: WorkspaceControlEnvelope.CodingKeys.self)
        try wire.encode(WorkspaceControlLimits.version, forKey: .v)
        try wire.encodeIfPresent(id, forKey: .id)
        try wire.encode(rawOperation, forKey: .op)
        try wire.encodeIfPresent(ok, forKey: .ok)
        try wire.encodeIfPresent(error, forKey: .error)
        try wire.encodeIfPresent(detail, forKey: .detail)
        try payload.entry?.fields.encode(to: encoder)
    }
}

extension WorkspaceRuntimeReport: Codable {
    private enum CodingKeys: String, CodingKey, CaseIterable {
        case runtime, hook, running, terminal, rows, columns = "cols", inputOwner = "input"
    }

    public init(from decoder: Decoder) throws {
        try requireKnownKeys(CodingKeys.self, in: decoder)
        let wire = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            runtime: try wire.decode(UUID.self, forKey: .runtime),
            hook: try wire.decodeIfPresent(String.self, forKey: .hook),
            running: try wire.decode(Bool.self, forKey: .running),
            terminal: try wire.decodeIfPresent(Bool.self, forKey: .terminal) ?? false,
            rows: try wire.decodeIfPresent(Int.self, forKey: .rows),
            columns: try wire.decodeIfPresent(Int.self, forKey: .columns),
            inputOwner: try wire.decodeIfPresent(Bool.self, forKey: .inputOwner) ?? false)
        let lowest = TerminalStreamLimits.minimumDimension
        guard WorkspaceControlCodec.within(rows, lowest...TerminalStreamLimits.maximumRows),
            WorkspaceControlCodec.within(columns, lowest...TerminalStreamLimits.maximumColumns)
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "dimension"))
        }
    }
}

func workspaceControlCode(_ error: WorkspaceSessionError) -> WorkspaceControlCode {
    switch error {
    case .notAcceptingRuntime(.closing):
        .workspaceClosing
    case .notAcceptingRuntime(.closed), .alreadyClosed:
        .workspaceClosed
    case .notAcceptingRuntime:
        .invalidRequest
    case .unknownRuntime, .unknownPreparedLaunch, .redemptionAlreadyAccepted:
        .runtimeNotFound
    case .childTeardownFailed:
        .childTeardownFailed
    case .publishRejected:
        .publishRejected
    case .runtimeLimit:
        .runtimeLimit
    case .ownedByLiveProcess, .recoveryInProgress, .unresolvedWorkspace:
        .recoveryRequired
    case .apply(.resourceStagingFailed):
        .resourceStagingFailed
    case .apply, .cleanupFailed, .preparationFailed:
        .invalidRequest
    }
}
