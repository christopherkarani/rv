import ArgumentParser
import RVDomain
import RVHistory

/// One change to what rv stops, as a value: nothing has happened yet.
struct GateChange {
    /// What the owner reads. `sheet`: the short form on the Touch ID sheet.
    /// Both as they are: the runner makes what the person typed safe to show.
    var summary: String
    var sheet: String?
    var asks: Asks
    /// The write. It gets the word the change is made on and passes it to
    /// the store, which refuses a loosening made on nobody's.
    var write: (borrowing ChangeAuthority) throws -> Reply

    init(
        summary: String, sheet: String? = nil, asks: Asks, write: @escaping (borrowing ChangeAuthority) throws -> Reply
    ) {
        self.summary = summary
        self.sheet = sheet
        self.asks = asks
        self.write = write
    }

    enum Asks {
        /// It only tightens, and what it tightens: no Touch ID.
        case nobody(tightening: String)
        /// The owner, wherever the command runs. rv does not look for a
        /// terminal first: a Mac shows Touch ID, Linux asks for the password
        /// at the controlling terminal. An agent can raise that prompt and
        /// cannot answer it.
        case owner
        /// The owner at a terminal; anyone else files it as a proposal, and
        /// so does the owner with `proposeOnly` (`--propose`).
        case ownerOrProposal(PolicyLoosen, proposeOnly: Bool)
    }
}

/// What a gate command decided. It decides; `GateRunner` does.
enum GateStep {
    case say(Reply)
    case make(GateChange)
}

/// A command that can change what rv stops. It returns the change and
/// leaves the asking, the write and the printing to `GateRunner`. Preflight's
/// `command-shapes` refuses a file that does one of them itself, and a store
/// refuses a loosening made on nobody's word (`ChangeAuthority`).
protocol GateCommand: AsyncParsableCommand {
    func step(in world: World) throws(Stop) -> GateStep
    /// The words for a write that failed. The default knows every settings
    /// store's refusals; a command with its own file adds its own.
    static func stop(for error: any Error) -> Stop
}

extension GateCommand {
    static func stop(for error: any Error) -> Stop {
        Stop(settingsError: error) ?? Stop("could not write config")
    }

    func run() async throws {
        do {
            try await GateRunner.live.run(self, in: .current())
        } catch {
            try error.end(Self.self)
        }
    }
}

/// The one place that asks the owner, files a proposal, writes and prints for
/// a gate command.
struct GateRunner: Sendable {
    var ask: @Sendable (_ summary: String, _ sheet: String?) async throws(Stop) -> OwnerApproval
    /// Files a loosening for the owner to decide later; what to print.
    var propose: @Sendable (PolicyLoosen) async throws(Stop) -> Reply
    var say: @Sendable (Reply) -> Void

    static let live = GateRunner(
        ask: { summary, sheet throws(Stop) in
            do {
                return try await OwnerConfirmation.check(summary, sheet: sheet)
            } catch let refused as OwnerConfirmation.Refused {
                throw Stop(refused)
            } catch {
                throw Stop("\(error)", reason: .needsOwner)
            }
        },
        propose: { change throws(Stop) in Reply(filed: try await LoosenRoute.file(change)) },
        say: { CommandContext.writeStdout($0.text) })

    func run<Command: GateCommand>(_ command: Command, in world: World) async throws(Stop) {
        switch try command.step(in: world) {
        case .say(let reply):
            say(reply)
        case .make(let change):
            switch change.asks {
            case .nobody(let what):
                try make(change, by: .tightening(what), as: Command.self)
            case .ownerOrProposal(let loosen, let proposeOnly) where proposeOnly || world.isOwnerTerminal == false:
                say(try await propose(loosen))
            case .owner, .ownerOrProposal:
                try make(change, by: .owner(try await approval(of: change)), as: Command.self)
            }
        }
    }

    private func approval(of change: GateChange) async throws(Stop) -> OwnerApproval {
        try await ask(DisplayedText.field(change.summary), change.sheet.map(DisplayedText.field))
    }

    private func make<Command: GateCommand>(
        _ change: GateChange, by authority: consuming ChangeAuthority, as command: Command.Type
    ) throws(Stop) {
        let reply: Reply
        do {
            reply = try change.write(authority)
        } catch let stop as Stop {
            throw stop
        } catch {
            throw Command.stop(for: error)
        }
        say(reply)
    }
}
