import Foundation
import RVDomain

// Per-op payloads for the workspace control wire. Each struct's properties
// are the op's wire fields, still optional where the receiving handler
// adjudicates presence. `entry` is the one table from a case to its op and
// fields; `init(operation:from:)` is the same table read the other way. The
// compiler asks for the line in `init` when `WorkspaceControlOp` gains a case,
// and for the one in `entry` when the payload does.

/// The fields one op carries. Every field is optional on the wire, so the
/// empty value exists and is what a failure reply carries.
protocol WorkspaceControlFields: Codable, Sendable, Equatable {
    init()
    /// The runtime the op addresses, when it names one.
    var runtime: UUID? { get }
}

extension WorkspaceControlFields {
    var runtime: UUID? { nil }
}

private struct NoFields: WorkspaceControlFields {}

/// Reads one op's fields from the frame being decoded, or the empty value.
private struct FieldSource {
    let decoder: Decoder?
    func callAsFunction<Fields: WorkspaceControlFields>() throws -> Fields {
        try decoder.map(Fields.init(from:)) ?? Fields()
    }
}

/// One validated client→server frame: correlation id plus typed payload.
struct WorkspaceControlRequestFrame: Sendable, Equatable {
    var id: UUID?
    var payload: WorkspaceControlRequestPayload

    /// Nil only for the explicit unknown-op case; `rawOperation` echoes it.
    var operation: WorkspaceControlOp? { payload.operation }
    /// Exact wire op for failure echoes. Never dispatch on this.
    var rawOperation: String { payload.rawOperation }
}

/// Typed payload for one client→server operation.
enum WorkspaceControlRequestPayload: Sendable, Equatable {
    struct Hello: WorkspaceControlFields { var token: UUID? }

    /// Launch fields shared by `launchRuntime` and
    /// `ensureTerminalRuntime`; each op's handler validates them.
    struct Launch: WorkspaceControlFields {
        var executable: String?
        var arguments: [String]?
        var resourceProfileID: String?
        var microvm: MicroVMLaunchOptions?
        /// The lighter box on Linux. Never what a launch gets without it.
        var agentCage: Bool?
        var hook: String?
        var io: String?
        var rows: Int?
        var columns: Int?
        /// Wall-clock deadline in seconds; the policy value caps it.
        var timeoutSeconds: UInt64?

        private enum CodingKeys: String, CodingKey {
            case executable, arguments, resourceProfileID, microvm, agentCage, hook, io, rows, columns = "cols"
            case timeoutSeconds = "timeout"
        }
    }

    struct LaunchAgent: WorkspaceControlFields {
        var agentDefinitionID: String?
        var arguments: [String]?
        var io: String?
        var rows: Int?
        var columns: Int?

        private enum CodingKeys: String, CodingKey {
            case agentDefinitionID, arguments, io, rows, columns = "cols"
        }
    }

    struct LaunchCustom: WorkspaceControlFields {
        var executable: String?
        var arguments: [String]?
        var customDefinitionDigest: String?
        var io: String?
        var rows: Int?
        var columns: Int?

        private enum CodingKeys: String, CodingKey {
            case executable, arguments, customDefinitionDigest, io, rows, columns = "cols"
        }
    }

    /// The runtime an op addresses (cancel/unsubscribe/acquire/release).
    struct RuntimeRef: WorkspaceControlFields { var runtime: UUID? }

    struct Subscribe: WorkspaceControlFields {
        var runtime: UUID?
        var features: [String]?
    }

    struct TerminalInput: WorkspaceControlFields {
        var runtime: UUID?
        /// Base64 PTY input (`TerminalBytesCodec`).
        var bytes: String?
    }

    struct Resize: WorkspaceControlFields {
        var runtime: UUID?
        var rows: Int?
        var columns: Int?

        private enum CodingKeys: String, CodingKey { case runtime, rows, columns = "cols" }
    }

    case hello(Hello)
    case capabilities
    case ping
    case describeWorkspace
    case listRuntimes
    case launchRuntime(Launch)
    case launchAgentRuntime(LaunchAgent)
    case launchCustomRuntime(LaunchCustom)
    case ensureTerminalRuntime(Launch)
    case cancelRuntime(RuntimeRef)
    case closeWorkspace
    case detach
    case subscribeTerminal(Subscribe)
    case unsubscribeTerminal(RuntimeRef)
    case terminalInput(TerminalInput)
    case acquireTerminalInput(RuntimeRef)
    case releaseTerminalInput(RuntimeRef)
    case resizeTerminal(Resize)
    /// A known server→client op sent by a client; the host refuses it
    /// after the same authorization check every known op gets.
    case unsupported(WorkspaceControlOp)
    /// An op this build does not know. Kept explicit so the host can
    /// echo the raw op in its failure reply.
    case unknown(rawOperation: String)

    var entry: (operation: WorkspaceControlOp, fields: any WorkspaceControlFields)? {
        switch self {
        case .hello(let fields): (.hello, fields)
        case .capabilities: (.capabilities, NoFields())
        case .ping: (.ping, NoFields())
        case .describeWorkspace: (.describeWorkspace, NoFields())
        case .listRuntimes: (.listRuntimes, NoFields())
        case .launchRuntime(let fields): (.launchRuntime, fields)
        case .launchAgentRuntime(let fields): (.launchAgentRuntime, fields)
        case .launchCustomRuntime(let fields): (.launchCustomRuntime, fields)
        case .ensureTerminalRuntime(let fields): (.ensureTerminalRuntime, fields)
        case .cancelRuntime(let fields): (.cancelRuntime, fields)
        case .closeWorkspace: (.closeWorkspace, NoFields())
        case .detach: (.detach, NoFields())
        case .subscribeTerminal(let fields): (.subscribeTerminal, fields)
        case .unsubscribeTerminal(let fields): (.unsubscribeTerminal, fields)
        case .terminalInput(let fields): (.terminalInput, fields)
        case .acquireTerminalInput(let fields): (.acquireTerminalInput, fields)
        case .releaseTerminalInput(let fields): (.releaseTerminalInput, fields)
        case .resizeTerminal(let fields): (.resizeTerminal, fields)
        case .unsupported(let operation): (operation, NoFields())
        case .unknown: nil
        }
    }

    init(operation raw: String, from decoder: Decoder) throws {
        guard let operation = WorkspaceControlOp(rawValue: raw) else {
            self = .unknown(rawOperation: raw)
            return
        }
        let fields = FieldSource(decoder: decoder)
        self = switch operation {
        case .hello: .hello(try fields())
        case .capabilities: .capabilities
        case .ping: .ping
        case .describeWorkspace: .describeWorkspace
        case .listRuntimes: .listRuntimes
        case .launchRuntime: .launchRuntime(try fields())
        case .launchAgentRuntime: .launchAgentRuntime(try fields())
        case .launchCustomRuntime: .launchCustomRuntime(try fields())
        case .ensureTerminalRuntime: .ensureTerminalRuntime(try fields())
        case .cancelRuntime: .cancelRuntime(try fields())
        case .closeWorkspace: .closeWorkspace
        case .detach: .detach
        case .subscribeTerminal: .subscribeTerminal(try fields())
        case .unsubscribeTerminal: .unsubscribeTerminal(try fields())
        case .terminalInput: .terminalInput(try fields())
        case .acquireTerminalInput: .acquireTerminalInput(try fields())
        case .releaseTerminalInput: .releaseTerminalInput(try fields())
        case .resizeTerminal: .resizeTerminal(try fields())
        case .workspaceClosed, .terminalReplayBegin, .terminalReplay, .terminalReplayEnd,
            .terminalOutput, .terminalInputOwner, .terminalWindow, .runtimeExited, .terminalOverflow:
            .unsupported(operation)
        }
    }

    var operation: WorkspaceControlOp? { entry?.operation }

    var rawOperation: String {
        if case .unknown(let raw) = self { raw } else { entry?.operation.rawValue ?? "" }
    }

    /// The one runtime this request acts on, for ops that name one. Nil for
    /// every other op, and nil when the field is missing (the handler then
    /// answers `invalidRequest`).
    var targetRuntime: UUID? { entry?.fields.runtime }

    /// The launch-shape limits encode checks before a frame may be sent.
    var launchShapeFits: Bool {
        switch self {
        case .launchRuntime(let launch), .ensureTerminalRuntime(let launch):
            WorkspaceControlCodec.argumentsFit(launch.arguments)
                && WorkspaceControlCodec.resourceProfileIDFits(launch.resourceProfileID)
        case .launchAgentRuntime(let launch):
            WorkspaceControlCodec.argumentsFit(launch.arguments)
                && WorkspaceControlCodec.agentDefinitionIDFits(launch.agentDefinitionID)
        case .launchCustomRuntime(let launch):
            WorkspaceControlCodec.argumentsFit(launch.arguments)
                && WorkspaceControlCodec.customDefinitionDigestFits(launch.customDefinitionDigest)
        default: true
        }
    }
}

/// One validated server→client frame. `ok`/`error`/`detail` are
/// envelope-level outcome fields, uniform across ops like `id`; the
/// payload carries only the op's own fields. Failure replies carry an
/// empty payload for the echoed op.
struct WorkspaceControlResponseFrame: Sendable, Equatable {
    var id: UUID?
    var ok: Bool?
    var error: String?
    var detail: String?
    var payload: WorkspaceControlResponsePayload

    /// Nil only for the explicit unknown-op case; `rawOperation` echoes it.
    var operation: WorkspaceControlOp? { payload.operation }
    /// Exact wire op for echoes. Never dispatch on this.
    var rawOperation: String { payload.rawOperation }
    /// Typed view of `error`; nil when absent or unknown.
    var code: WorkspaceControlCode? {
        get { error.flatMap(WorkspaceControlCode.init(rawValue:)) }
        set { error = newValue?.rawValue }
    }

    /// What a `workspaceClosed` event says about the close.
    enum CloseNotice: Sendable, Equatable {
        /// Teardown has started; the outcome follows.
        case closing
        case closed
        /// The close did not finish, so the workspace is not closed.
        case failed
    }

    /// Nil for any other frame. A host that sends one notice, up front,
    /// says `closed`.
    var closeNotice: CloseNotice? {
        guard case .workspaceClosed(let workspace) = payload else { return nil }
        if ok == false { return .failed }
        return workspace.phase == WorkspaceLifecycle.closing.rawValue ? .closing : .closed
    }

    /// Failure echoing the incoming request's wire op, even when unknown.
    static func failure(
        request: WorkspaceControlRequestFrame,
        code: WorkspaceControlCode,
        detail: String? = nil
    ) -> WorkspaceControlResponseFrame {
        WorkspaceControlResponseFrame(
            id: request.id,
            ok: false,
            error: code.rawValue,
            detail: detail.map(boundedDenialDetail),
            payload: .empty(echoing: request.rawOperation)
        )
    }

    /// Failure for a known operation; unknown-op echoes use the
    /// `request:` overload.
    static func failure(
        id: UUID?,
        operation: WorkspaceControlOp,
        code: WorkspaceControlCode
    ) -> WorkspaceControlResponseFrame {
        WorkspaceControlResponseFrame(
            id: id,
            ok: false,
            error: code.rawValue,
            payload: .empty(for: operation)
        )
    }

    /// Clamp denial detail to the wire bound on a scalar boundary and
    /// strip control characters: the detail renders in client chrome,
    /// where control bytes must never become terminal control.
    static func boundedDenialDetail(_ raw: String) -> String {
        let filtered = String(raw.unicodeScalars.filter {
            CharacterSet.controlCharacters.contains($0) == false
        })
        var cut = filtered
        while cut.utf8.count > WorkspaceControlLimits.maxDetailBytes, cut.isEmpty == false {
            cut.removeLast()
        }
        return cut
    }
}

/// Typed payload for one server→client operation (reply or event).
enum WorkspaceControlResponsePayload: Sendable, Equatable {
    struct Hello: WorkspaceControlFields {
        var workspace: UUID?
        var host: UUID?
    }

    struct Capabilities: WorkspaceControlFields { var features: [String]? }

    struct Ping: WorkspaceControlFields { var host: UUID? }

    /// Workspace description shared by describe/close/workspaceClosed.
    struct Workspace: WorkspaceControlFields {
        var workspace: UUID?
        var host: UUID?
        var phase: String?
        var project: String?
        var attached: Int?
    }

    struct ListRuntimes: WorkspaceControlFields { var runtimes: [WorkspaceRuntimeReport]? }

    /// Launch outcome shared by the launch family replies.
    struct Launch: WorkspaceControlFields {
        var runtime: UUID?
        var hook: String?
        var running: Bool?
        var rows: Int?
        var columns: Int?
        var terminal: Bool?
        var inputOwner: Bool?
        var created: Bool?

        private enum CodingKeys: String, CodingKey {
            case runtime, hook, running, rows, columns = "cols", terminal, inputOwner = "input", created
        }
    }

    /// Bare runtime acknowledgement (cancel/unsubscribe/input/overflow).
    struct RuntimeRef: WorkspaceControlFields { var runtime: UUID? }

    struct Subscribe: WorkspaceControlFields {
        var runtime: UUID?
        var rows: Int?
        var columns: Int?
        var terminal: Bool?

        private enum CodingKeys: String, CodingKey { case runtime, rows, columns = "cols", terminal }
    }

    /// Input-owner state (acquire/release replies and the owner event).
    struct InputOwner: WorkspaceControlFields {
        var runtime: UUID?
        var inputOwner: Bool?

        private enum CodingKeys: String, CodingKey { case runtime, inputOwner = "input" }
    }

    /// Terminal dimensions (resize reply and the window event).
    struct Window: WorkspaceControlFields {
        var runtime: UUID?
        var rows: Int?
        var columns: Int?

        private enum CodingKeys: String, CodingKey { case runtime, rows, columns = "cols" }
    }

    struct ReplayBegin: WorkspaceControlFields {
        var runtime: UUID?
        var batch: UUID?
        var truncated: Bool?
        var replayLength: Int?
    }

    /// One sequenced chunk of PTY bytes (replay and live output).
    struct Chunk: WorkspaceControlFields {
        var runtime: UUID?
        var sequence: Int64?
        /// Base64 PTY bytes (`TerminalBytesCodec`).
        var bytes: String?
    }

    struct ReplayEnd: WorkspaceControlFields {
        var runtime: UUID?
        var batch: UUID?
    }

    struct RuntimeExited: WorkspaceControlFields {
        var runtime: UUID?
        var running: Bool?
        var exitStatus: Int32?
        /// The host's deadline in seconds, set only when that deadline
        /// stopped the runtime.
        var timedOutAfter: UInt64?

        private enum CodingKeys: String, CodingKey { case runtime, running, exitStatus = "exit", timedOutAfter }
    }

    case hello(Hello)
    case capabilities(Capabilities)
    case ping(Ping)
    case describeWorkspace(Workspace)
    case listRuntimes(ListRuntimes)
    case launchRuntime(Launch)
    case launchAgentRuntime(Launch)
    case launchCustomRuntime(Launch)
    case ensureTerminalRuntime(Launch)
    case cancelRuntime(RuntimeRef)
    case closeWorkspace(Workspace)
    case detach
    case workspaceClosed(Workspace)
    case subscribeTerminal(Subscribe)
    case unsubscribeTerminal(RuntimeRef)
    case terminalInput(RuntimeRef)
    case acquireTerminalInput(InputOwner)
    case releaseTerminalInput(InputOwner)
    case resizeTerminal(Window)
    case terminalReplayBegin(ReplayBegin)
    case terminalReplay(Chunk)
    case terminalReplayEnd(ReplayEnd)
    case terminalOutput(Chunk)
    case terminalInputOwner(InputOwner)
    case terminalWindow(Window)
    case runtimeExited(RuntimeExited)
    case terminalOverflow(RuntimeRef)
    /// An op this build does not know, kept explicit so adapters fail
    /// closed on it instead of misreading another op's fields.
    case unknown(rawOperation: String)

    var entry: (operation: WorkspaceControlOp, fields: any WorkspaceControlFields)? {
        switch self {
        case .hello(let fields): (.hello, fields)
        case .capabilities(let fields): (.capabilities, fields)
        case .ping(let fields): (.ping, fields)
        case .describeWorkspace(let fields): (.describeWorkspace, fields)
        case .listRuntimes(let fields): (.listRuntimes, fields)
        case .launchRuntime(let fields): (.launchRuntime, fields)
        case .launchAgentRuntime(let fields): (.launchAgentRuntime, fields)
        case .launchCustomRuntime(let fields): (.launchCustomRuntime, fields)
        case .ensureTerminalRuntime(let fields): (.ensureTerminalRuntime, fields)
        case .cancelRuntime(let fields): (.cancelRuntime, fields)
        case .closeWorkspace(let fields): (.closeWorkspace, fields)
        case .detach: (.detach, NoFields())
        case .workspaceClosed(let fields): (.workspaceClosed, fields)
        case .subscribeTerminal(let fields): (.subscribeTerminal, fields)
        case .unsubscribeTerminal(let fields): (.unsubscribeTerminal, fields)
        case .terminalInput(let fields): (.terminalInput, fields)
        case .acquireTerminalInput(let fields): (.acquireTerminalInput, fields)
        case .releaseTerminalInput(let fields): (.releaseTerminalInput, fields)
        case .resizeTerminal(let fields): (.resizeTerminal, fields)
        case .terminalReplayBegin(let fields): (.terminalReplayBegin, fields)
        case .terminalReplay(let fields): (.terminalReplay, fields)
        case .terminalReplayEnd(let fields): (.terminalReplayEnd, fields)
        case .terminalOutput(let fields): (.terminalOutput, fields)
        case .terminalInputOwner(let fields): (.terminalInputOwner, fields)
        case .terminalWindow(let fields): (.terminalWindow, fields)
        case .runtimeExited(let fields): (.runtimeExited, fields)
        case .terminalOverflow(let fields): (.terminalOverflow, fields)
        case .unknown: nil
        }
    }

    /// `decoder` nil gives the field-less payload a failure reply carries.
    init(operation raw: String, from decoder: Decoder?) throws {
        guard let operation = WorkspaceControlOp(rawValue: raw) else {
            self = .unknown(rawOperation: raw)
            return
        }
        let fields = FieldSource(decoder: decoder)
        self = switch operation {
        case .hello: .hello(try fields())
        case .capabilities: .capabilities(try fields())
        case .ping: .ping(try fields())
        case .describeWorkspace: .describeWorkspace(try fields())
        case .listRuntimes: .listRuntimes(try fields())
        case .launchRuntime: .launchRuntime(try fields())
        case .launchAgentRuntime: .launchAgentRuntime(try fields())
        case .launchCustomRuntime: .launchCustomRuntime(try fields())
        case .ensureTerminalRuntime: .ensureTerminalRuntime(try fields())
        case .cancelRuntime: .cancelRuntime(try fields())
        case .closeWorkspace: .closeWorkspace(try fields())
        case .detach: .detach
        case .workspaceClosed: .workspaceClosed(try fields())
        case .subscribeTerminal: .subscribeTerminal(try fields())
        case .unsubscribeTerminal: .unsubscribeTerminal(try fields())
        case .terminalInput: .terminalInput(try fields())
        case .acquireTerminalInput: .acquireTerminalInput(try fields())
        case .releaseTerminalInput: .releaseTerminalInput(try fields())
        case .resizeTerminal: .resizeTerminal(try fields())
        case .terminalReplayBegin: .terminalReplayBegin(try fields())
        case .terminalReplay: .terminalReplay(try fields())
        case .terminalReplayEnd: .terminalReplayEnd(try fields())
        case .terminalOutput: .terminalOutput(try fields())
        case .terminalInputOwner: .terminalInputOwner(try fields())
        case .terminalWindow: .terminalWindow(try fields())
        case .runtimeExited: .runtimeExited(try fields())
        case .terminalOverflow: .terminalOverflow(try fields())
        }
    }

    var operation: WorkspaceControlOp? { entry?.operation }

    var rawOperation: String {
        if case .unknown(let raw) = self { raw } else { entry?.operation.rawValue ?? "" }
    }

    /// The runtime this payload addresses, when its op names one.
    var runtime: UUID? { entry?.fields.runtime }

    /// Field-less payload for `op`, used by failure replies whose wire
    /// shape carries only the envelope outcome fields.
    static func empty(for op: WorkspaceControlOp) -> WorkspaceControlResponsePayload {
        empty(echoing: op.rawValue)
    }

    /// Field-less payload echoing a raw wire op, known or unknown.
    static func empty(echoing rawOperation: String) -> WorkspaceControlResponsePayload {
        (try? .init(operation: rawOperation, from: nil)) ?? .unknown(rawOperation: rawOperation)
    }
}
