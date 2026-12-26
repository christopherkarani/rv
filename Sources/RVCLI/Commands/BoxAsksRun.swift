import ArgumentParser
import Foundation
import RVDomain
import RVIPC
import RVTheme

/// rvd's two methods for a box's asks, as the CLI reaches them.
protocol BoxAskServicing: Sendable {
    func listBoxAsks() async -> Result<ListBoxAsksReply, ServiceClient.ServiceCommandError>
    func decideBoxAsk(_ params: DecideBoxAskParams) async -> Result<DecideBoxAskReply, ServiceClient.ServiceCommandError>
}

extension ServiceClient: BoxAskServicing {}

/// `rv box asks`. Not a registered subcommand: `BoxCommand` hands it the
/// words after `asks`.
struct BoxAsksCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "asks",
        abstract: "What boxes ask you for now."
    )

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "box asks", format: format)
        let seams = BoxAsksRun.seams()
        let rows = try await BoxAsksRun.load(seams)
        if ctx.explicitRobot {
            ctx.writeStdout(try RobotJSON.encode(BoxAsks.Document(rows), options: .compactISO8601) + "\n")
        } else {
            ctx.writeStdout(BoxAsks.text(rows, home: seams.home(), now: seams.now(), ink: Ink(ctx.appearance.palette)))
        }
    }
}

/// Where the owner answers a box on a system without rv's approval window.
/// rvd holds each ask, checks the password and lets exactly the shown
/// request through, once.
enum BoxAsksRun {
    /// What a test context stands in for.
    struct Seams: Sendable {
        var service: any BoxAskServicing
        /// Each open box's project, by workspace session.
        var projects: @Sendable () -> [UUID: String]
        var home: @Sendable () -> String?
        var now: @Sendable () -> Date = { Date() }
    }

    static func seams() -> Seams {
        if let context = CLIProcess.context {
            return context.boxAsks ?? Seams(service: UnreachableBoxAsks(), projects: { [:] }, home: { nil })
        }
        return Seams(
            service: ServiceClient(),
            projects: {
                guard let home = BoxRun.passwdHome() else { return [:] }
                return Dictionary(
                    BoxRun.listings(home: home).map { ($0.workspace, $0.project) }, uniquingKeysWith: { first, _ in first })
            },
            home: { BoxRun.passwdHome()?.rawValue })
    }

    static func load(_ seams: Seams) async throws -> [BoxAsks.Row] {
        let answer = await seams.service.listBoxAsks()
        guard case .success(let reply) = answer else {
            try CommandContext.failError(unread(answer), label: "Find out why:", commands: ["rv doctor"])
        }
        guard reply.asks.isEmpty == false else { return [] }
        let projects = seams.projects()
        return reply.asks.map { BoxAsks.Row(ask: $0, project: projects[$0.workspace]) }
    }

    static func answer(_ request: BoxAnswerRequest) async throws {
        let command = BoxAnswerRequest.command(request.decision)
        guard LoosenRoute.isOwnerTerminal() else {
            try CommandContext.failError(
                "\(command) needs you at your own terminal; nothing was sent", exitCode: OwnerConfirmation.refusalExitCode)
        }
        let seams = seams()
        let rows = try await load(seams)
        let row: BoxAsks.Row
        switch BoxAsks.choose(request.ask, from: rows) {
        case .one(let only): row = only
        case .none:
            try CommandContext.failError(
                "Nothing waits for you. An ask lasts 15 minutes; the agent can send its request again")
        case .several:
            CommandContext.writeStdout(BoxAsks.text(rows, home: seams.home(), now: seams.now()))
            try CommandContext.failError("More than one waits; name the one you mean", commands: ["\(command) \(BoxAsks.id(rows[0].ask))"])
        case .unknown(let id):
            try CommandContext.failError(
                "Nothing that waits is called \(DisplayedText.field(id))", label: "See them:", commands: [BoxAsks.command])
        }
        CommandContext.writeStdout(BoxAsks.question(row, request.decision, home: seams.home(), now: seams.now()))
        let id = BoxAsks.id(row.ask)
        let proof = try OwnerPasswordProof.read(
            "\(request.decision.rawValue) \(id)", fingerprint: BoxAsks.fingerprint(row.ask))
        let answer = await seams.service.decideBoxAsk(DecideBoxAskParams(
            id: row.ask.id, digest: row.ask.digest, decision: request.decision, proof: proof,
            clientSemver: ProtocolVersion.serviceSemver))
        try finish(answer, ask: row.ask, summary: "\(request.decision == .approve ? "approving" : "declining") \(id)")
    }

    private static func finish(
        _ answer: Result<DecideBoxAskReply, ServiceClient.ServiceCommandError>, ask: BoxAsk,
        summary: String
    ) throws {
        guard case .success(let reply) = answer else {
            // rvd may have acted before its answer was lost, so this never
            // says that nothing happened.
            if case .failure(.transport) = answer {
                try CommandContext.failError(
                    "rvd gave no answer rv could read, so your answer may or may not count", label: "See what still waits:",
                    commands: [BoxAsks.command])
            }
            try CommandContext.failError(
                "rvd would not take your answer; nothing was sent", label: "Find out why:", commands: ["rv doctor"])
        }
        switch reply.outcome {
        case .approved: CommandContext.writeStdout(BoxAsks.answered(ask, .approve))
        case .declined: CommandContext.writeStdout(BoxAsks.answered(ask, .decline))
        case .changed:
            try CommandContext.failError(
                "That is no longer what the box asks for; nothing was sent", label: "Look again:", commands: [BoxAsks.command])
        case .notWaiting:
            try CommandContext.failError(
                "It stopped waiting before your answer; nothing was sent. The agent can send its request again")
        case .ownerRefused:
            try OwnerPasswordProof.fail(reply.owner, summary: summary)
        }
    }

    private static func unread(_ answer: Result<ListBoxAsksReply, ServiceClient.ServiceCommandError>) -> String {
        switch answer {
        case .success, .failure(.transport): "rvd gave no answer rv could read, so what boxes ask for can't be shown"
        case .failure(.service): "rvd is running but would not say what boxes ask for"
        case .failure(.noTransport): "rvd is not reachable, so what boxes ask for can't be shown"
        }
    }
}

/// An installed test context without a stand-in never reaches the live rvd.
private struct UnreachableBoxAsks: BoxAskServicing {
    func listBoxAsks() async -> Result<ListBoxAsksReply, ServiceClient.ServiceCommandError> { .failure(.noTransport) }
    func decideBoxAsk(_ params: DecideBoxAskParams) async -> Result<DecideBoxAskReply, ServiceClient.ServiceCommandError> {
        .failure(.noTransport)
    }
}
