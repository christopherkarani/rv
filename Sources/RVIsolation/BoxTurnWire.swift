/// `rv undo` in the box: the Mac asks the project's holder to run one
/// fixed `rv-box-turns` verb in the guest, as the guest user, and hears its
/// output and exit status. Turns are recorded in the guest after every
/// agent turn (Claude Code's Stop hook, Codex's notify) and when a session
/// starts (the holder), in a shadow git repository beside the tree
/// (`Packages/rv-microvm/image/guest-init/rv-box-turns`).
///
/// This file is compiled into two modules: `RVMicroVMCore/BoxTurnWire.swift`
/// in `Packages/rv-microvm` is a symlink to it. Keep it pure: no imports,
/// no I/O.

/// What `rv-box-turns` is asked to do. The Mac may ask for ``list`` and
/// ``undo`` only; ``start`` is the holder's own, at a session's start.
package enum BoxTurnVerb: String, Codable, Equatable, Sendable, CaseIterable {
    case list
    case undo
    case start

    /// Where the agent image installs the script.
    package static let guestPath = "/usr/local/bin/rv-box-turns"
    /// `rv-box-turns undo`: there was no turn to rewind.
    package static let nothingStatus: Int32 = 3
    /// `rv-microvm turn`: no holder answers, so the box is not running.
    package static let notRunningStatus: Int32 = 69

    /// Guest argv. Fixed words only: nothing from the request reaches it.
    package var guestArguments: [String] {
        switch self {
        case .list: [Self.guestPath, "list"]
        case .undo: [Self.guestPath, "undo"]
        case .start: [Self.guestPath, "checkpoint", "start"]
        }
    }

    /// A verb the Mac may send over the holder socket, or nil.
    package static func requested(_ raw: String?) -> BoxTurnVerb? {
        guard let raw, let verb = BoxTurnVerb(rawValue: raw), verb != .start else { return nil }
        return verb
    }

    /// The hook command an agent's settings run after each turn. The test
    /// keeps an older image (no script yet) from failing every turn.
    package static let hookCommand = "[ ! -x \(guestPath) ] || \(guestPath) checkpoint turn"
    /// The same, for a session's start (Claude Code's SessionStart).
    package static let startHookCommand = "[ ! -x \(guestPath) ] || \(guestPath) checkpoint start"
}

extension BoxAttachRequest {
    /// A turn request is schema 2: a holder from before turns checks for 1
    /// and refuses it, rather than start it as an agent.
    package static let turnSchema = 2

    /// The request `rv-microvm turn` sends.
    package static func turn(project: String, verb: BoxTurnVerb) -> BoxAttachRequest {
        var request = BoxAttachRequest(
            project: project, image: "", agent: "rv-turns", command: [], environment: [], terminal: false,
            relayPorts: [], publishPorts: [])
        request.schema = turnSchema
        request.turn = verb.rawValue
        return request
    }

    /// The verb of a well-formed turn request, or nil.
    package var turnVerb: BoxTurnVerb? {
        guard schema == Self.turnSchema, command.isEmpty, environment.isEmpty, homeStage == nil else { return nil }
        return BoxTurnVerb.requested(turn)
    }
}
