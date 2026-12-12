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

/// What `rv-box-turns` is asked to do. The Mac may ask for ``list``,
/// ``undo``, ``now``, ``log`` and ``runs`` only; ``start`` is the holder's
/// own, at a session's start.
package enum BoxTurnVerb: String, Codable, Equatable, Sendable, CaseIterable {
    case list
    case undo
    case start
    /// Busy or idle since when, and what changed since the newest
    /// checkpoint (`rv term`). Reads only: records nothing.
    case now
    /// Every busy and idle mark (`rv term`): a turn that changed no
    /// files leaves no checkpoint. Reads only.
    case log
    /// The newest OpenCode run receipt's summary (`rv opencode`'s receipt
    /// on the way home): read only, a fixed script, no image change.
    case runs

    /// Where the agent image installs the script.
    package static let guestPath = "/usr/local/bin/rv-box-turns"
    /// `rv-box-turns undo`: there was no turn to rewind.
    package static let nothingStatus: Int32 = 3
    /// `rv-microvm turn`: no holder answers, so the box is not running.
    package static let notRunningStatus: Int32 = 69

    /// Guest argv for the main seat. Fixed words only: nothing from the
    /// request reaches it.
    package var guestArguments: [String] { guestArguments(seat: nil) }

    /// Guest argv for `seat` (a joining agent's ``BoxAgentSeat/seatName``,
    /// nil for the main seat). Each seat keeps its own turn record. The
    /// start checkpoint finds its seat from the working directory the
    /// holder runs it in. Nil for a seat name rv does not make.
    package func guestArguments(seat: String?) -> [String] {
        let chosen: [String]
        if let seat, self != .start {
            chosen = BoxAgentSeat.isSeatName(seat) ? ["--seat", seat] : ["--seat", "invalid"]
        } else {
            chosen = []
        }
        switch self {
        case .list: return [Self.guestPath] + chosen + ["list"]
        case .undo: return [Self.guestPath] + chosen + ["undo"]
        case .now: return [Self.guestPath] + chosen + ["now"]
        case .log: return [Self.guestPath] + chosen + ["log"]
        case .start: return [Self.guestPath, "checkpoint", "start"]
        case .runs: return ["/bin/sh", "-c", Self.runsScript]
        }
    }

    /// Where rv's OpenCode plugin writes run receipts in the guest
    /// (`BoxOpenCodeHome.guestReceipts`).
    package static let receiptsDirectory = "/rv/project/.rv-runs"

    /// The newest receipt of a person's session (its `start` row names no
    /// parent): its first row, how many turns ended, and the last usage
    /// row, each tagged and capped. Nothing when there is none.
    package static let runsScript = [
        "for f in $(ls -t \(receiptsDirectory)/opencode-*.jsonl 2>/dev/null); do",
        "first=$(head -n 1 \"$f\" | head -c 4096);",
        "case \"$first\" in *'\"parentID\"'*) continue ;; esac;",
        "printf 'start\\t%s\\n' \"$first\";",
        "printf 'turns\\t%s\\n' \"$(grep -c '\"type\":\"turn\"' \"$f\")\";",
        "printf 'usage\\t%s\\n' \"$(grep '\"type\":\"usage\"' \"$f\" | tail -n 1 | head -c 4096)\";",
        "exit 0;",
        "done; exit 0",
    ].joined(separator: " ")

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
    /// A turn began (Claude Code's UserPromptSubmit): the seat is busy. An
    /// image whose script has no `mark` prints its usage and the test
    /// keeps the hook from failing the prompt.
    package static let busyHookCommand = "[ ! -x \(guestPath) ] || \(guestPath) mark busy 2>/dev/null || true"
}

extension BoxAttachRequest {
    /// A turn request is schema 2: a holder from before turns checks for 1
    /// and refuses it, rather than start it as an agent.
    package static let turnSchema = 2

    /// The request `rv-microvm turn` sends: `turn` is the verb, or
    /// `<verb>@<seat>` for a joining agent's seat, which a holder from
    /// before seats refuses rather than run on the main seat.
    package static func turn(project: String, verb: BoxTurnVerb, seat: String? = nil) -> BoxAttachRequest {
        var request = BoxAttachRequest(
            project: project, image: "", agent: "rv-turns", command: [], environment: [], terminal: false,
            relayPorts: [], publishPorts: [])
        request.schema = turnSchema
        request.turn = seat.map { "\(verb.rawValue)@\($0)" } ?? verb.rawValue
        return request
    }

    /// The verb of a well-formed turn request, or nil.
    package var turnVerb: BoxTurnVerb? { turnTarget?.verb }

    /// The verb and seat (nil: the main seat) of a well-formed turn
    /// request, or nil. A seat must be a name rv makes.
    package var turnTarget: (verb: BoxTurnVerb, seat: String?)? {
        guard schema == Self.turnSchema, command.isEmpty, environment.isEmpty, homeStage == nil, let turn else {
            return nil
        }
        let parts = turn.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let verb = BoxTurnVerb.requested(parts[0]) else { return nil }
        guard parts.count == 2 else { return (verb, nil) }
        guard BoxAgentSeat.isSeatName(parts[1]) else { return nil }
        return (verb, parts[1])
    }

    /// `--seat` of `rv undo` as a seat name: `rv/codex-1` or `codex-1`;
    /// nil, `main` or the empty word for the main seat. A failure for
    /// anything else.
    package static func turnSeat(_ raw: String?) -> Result<String?, TurnSeatRefusal> {
        guard let raw, raw.isEmpty == false, raw != "main" else { return .success(nil) }
        let name = raw.hasPrefix("rv/") ? String(raw.dropFirst(3)) : raw
        return BoxAgentSeat.isSeatName(name) ? .success(name) : .failure(TurnSeatRefusal(raw: raw))
    }

    package struct TurnSeatRefusal: Error, Equatable, Sendable {
        package let raw: String
    }
}
