import Foundation
import RVDomain

/// The incarnation a workspace host registers with rvd. Routing only: rvd
/// also checks which program is asking, and that it is still connected.
public struct HostBridgeRegistration: Codable, Sendable, Equatable {
    public let workspace: UUID
    public let host: UUID
    public let generation: UUID

    public init(workspace: UUID, host: UUID, generation: UUID) {
        self.workspace = workspace
        self.host = host
        self.generation = generation
    }
}

/// macOS: one shell command a host asks rvd to judge for a live agent.
public struct HostBridgeEvaluation: Codable, Sendable {
    public let id: UUID
    public let reference: AgentPrincipalReference
    public let params: EvaluateParams

    public init(id: UUID, reference: AgentPrincipalReference, params: EvaluateParams) {
        self.id = id
        self.reference = reference
        self.params = params
    }
}

// MARK: - The host's line to rvd on Linux
//
// macOS carries these calls over XPC (`HostActionApprovalWire`). Linux has
// rvd's Unix socket: after the usual hello the host sends a
// `HostLineOpening`, and from rvd's `opened` on, `HostLineMessage`s go both
// ways in any order. The host asks about approvals; rvd asks whether an
// agent still runs. Both ends come from one install, so there is no version
// to agree on beyond the hello's.
//
// Nothing here is authority. Each end first checks which program is at the
// other end of the socket, and rvd re-proves the agent live for every call.

/// The host's first frame after the hello.
public struct HostLineOpening: Codable, Sendable, Equatable {
    public static let line = "rv.host-line.v1"
    /// Longer than any opening, and shorter than most requests.
    public static let maxBytes = 1_024

    public let line: String
    public let registration: HostBridgeRegistration

    public init(registration: HostBridgeRegistration) {
        self.line = Self.line
        self.registration = registration
    }

    /// Nil when `body` is any other frame.
    public static func read(_ body: Data) -> HostLineOpening? {
        guard body.count <= maxBytes, let opening = try? IPCJSON.decode(Self.self, from: body),
            opening.line == line
        else { return nil }
        return opening
    }
}

/// One frame on an open line. An answer carries the id of its question.
public struct HostLineMessage: Codable, Sendable, Equatable {
    public enum Body: Codable, Sendable, Equatable {
        /// rvd's answers to the opening.
        case opened
        case refused

        /// The host's questions.
        case create(HostActionApprovalCreateDTO)
        case status(HostActionApprovalStatusDTO)
        case consume(HostActionApprovalConsumeDTO)
        case cancel(HostActionApprovalCancelDTO)

        /// rvd's answers. `denied` never says why.
        case created(HostActionApprovalCreatedDTO)
        case standing(HostActionApprovalStatusReplyDTO)
        case decided(HostActionApprovalDecisionDTO)
        case denied

        /// rvd's question, and the host's answer: nil when that agent has ended.
        case isActive(AgentPrincipalReference)
        case active(AgentPrincipalValidity?)

        public var isQuestion: Bool {
            switch self {
            case .create, .status, .consume, .cancel, .isActive: true
            case .opened, .refused, .created, .standing, .decided, .denied, .active: false
            }
        }
    }

    public let id: UInt64
    public let body: Body

    public init(id: UInt64, body: Body) {
        self.id = id
        self.body = body
    }
}
