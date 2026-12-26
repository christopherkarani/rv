import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
import RVTheme
import Synchronization

/// `rv mcp remove linear` as the approved page draws it
/// (https://claude.ai/artifact/V57GknEoLG5ZzuuUoxV7MM, 22 Dec 2026): who
/// uses the server and what goes with it, one question that also offers to
/// just turn it off, Touch ID, and how to have it back. It leaves every app
/// and every open box without a restart. `forget`, `rm` and `delete` are
/// the same command, and an app's name still puts that app back as it was
/// (`MCPAdoptRun.remove`).
enum MCPRemoveServerRun {
    static var command: String { "\(CommandVocabulary.Command.mcp.invocation) remove" }

    /// What the word after `rv mcp remove` names.
    enum Target: Equatable {
        case server(String)
        case app(MCPHost)
        /// One letter off a server rv has.
        case near(String)
        case unknown
    }

    static func target(_ word: String, servers: [String]) -> Target {
        if let exact = servers.first(where: { $0 == word }) ?? servers.first(where: { $0.lowercased() == word.lowercased() }) {
            return .server(exact)
        }
        if let app = MCPHost(word: word) { return .app(app) }
        return UnknownCommand.suggestion(for: word, among: servers).map(Target.near) ?? .unknown
    }

    struct Seams: Sendable {
        var ask: @Sendable (InkChoice) -> Int
        /// Folders with a box open now.
        var boxes: @Sendable () -> [String] = { [] }
        var now: @Sendable () -> Date = Date.init

        static func live(_ home: HomeDirectory) -> Seams {
            Seams(ask: { $0.ask() }, boxes: { MCPAddServerRun.openBoxes(home) })
        }
    }

    /// Returns false when nothing was removed or turned off.
    static func run(
        _ name: String, environment: MCPEnvironment, rvPath: String, rvExecutable: String, preview: Bool = false,
        steps: inout InkSteps, width: Int, seams: Seams
    ) async -> Result<Bool, CommandFailure> {
        let ink = steps.ink
        if preview == false, environment.hasTerminal() == false {
            return .failure(MCPRun.needsTerminal("remove \(MCPDisplayedText.field(name))", "nothing changed"))
        }
        let base: MCPRun.MCPStoredConfiguration
        switch MCPRun.readSnapshot(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): base = loaded
        }
        guard let server = base.configuration.server(named: name) else { return .failure(unknown(name, ink: ink)) }
        // Signing what is left would also approve an edit nobody looked at.
        let integrity = MCPIntegrity.status(
            of: base.bytes, configDirectory: environment.configDirectory, signing: environment.approvalSigning)
        if case .unsupportedPlatform = integrity {
            return .failure(MCPAddServerText.stop(
                "rv has nowhere to keep your approval here. Nothing changed.", next: "sudo rv mcp custodian install", ink: ink))
        }
        guard integrity.isTrusted else {
            return .failure(MCPAddServerText.stop(
                "rv's list was changed outside rv, so look at that first. Nothing changed.", next: "rv mcp fix", ink: ink))
        }
        let input: MCPGlance.Input
        switch MCPGlanceRun.gather(environment, project: nil, rvExecutable: rvExecutable, now: seams.now()) {
        case .failure(let failure): return .failure(failure)
        case .success(let gathered): input = gathered
        }
        let facts = facts(server, input, environment: environment, boxes: seams.boxes(), now: seams.now())
        steps.margin = "  "
        for line in about(facts, ink: ink, width: width) { steps.line(line) }
        steps.line()
        if preview {
            steps.line("  " + ink.detail("Nothing changed yet."))
            return .success(false)
        }
        let answers = facts.isOff ? ["Yes", "no"] : ["Yes", "just turn it off", "no"]
        let answer = seams.ask(InkChoice(ink: ink, question: "Remove \(facts.shown)?", answers: answers))
        if answer == 1, facts.isOff == false { return turnOff(name, environment: environment, steps: &steps) }
        guard answer == 0 else {
            steps.line("  " + ink.detail("Nothing changed."))
            return .success(false)
        }
        return await take(
            server, facts, base: base, input: input, environment: environment, rvPath: rvPath, steps: &steps, width: width, seams: seams)
    }

    // MARK: What it says first

    struct Facts: Sendable {
        var shown: String
        var state: String
        var verdict: Verdict
        var isOff: Bool
        /// Agents have it now: on, and nothing in its way.
        var works: Bool
        var used: String
        var signedIn: Bool
        var keys: [KeyService]
        /// Apps that had it in their own list before rv.
        var had: [MCPHost]
        /// Apps that start it themselves, around rv: rv can't take it there.
        var own: [MCPHost]
        var reach: String?
    }

    static func facts(
        _ server: MCPServerDefinition, _ input: MCPGlance.Input, environment: MCPEnvironment, boxes: [String], now: Date
    ) -> Facts {
        let page = MCPServerRun.pageInput(server, input, tools: [])
        let entries = MCPInventory.discover(
            home: environment.home, project: nil, environment: environment.processEnvironment).entries
        let isOff = page.offForEveryone, works = isOff == false && page.need == nil
        let places = [
            MCPServerFacts.names(MCPServerFacts.apps(input.rows, serving: server.name)),
            MCPServerFacts.boxes(boxes, home: environment.home),
        ].compactMap { $0 }
        return Facts(
            shown: MCPGlance.shownName(server.name), state: isOff ? "off" : works ? "on" : "needs you",
            verdict: isOff ? .off : works ? .on : .watching, isOff: isOff, works: works,
            used: MCPServerFacts.used(page.activity, isOff: isOff, now: now),
            signedIn: environment.oauthTokens.holds(server.name), keys: MCPServerFacts.keys(server),
            had: MCPAdoption.hadBefore(server, configDirectory: environment.configDirectory),
            own: MCPAdoption.startsItself(server, entries: entries),
            reach: works && places.isEmpty == false ? places.joined(separator: " · ") : nil)
    }

    static func about(_ facts: Facts, ink: Ink, width: Int) -> [String] {
        var lines = [ink.header("mcp · \(facts.shown)", state: facts.verdict, right: facts.state, width: width), "", "  " + facts.used]
        let signIn = facts.signedIn ? ", and rv deletes its sign-in" : ""
        lines.append("  " + (facts.works
            ? "Every agent loses it now\(signIn)."
            : facts.signedIn ? "rv deletes its setup and its sign-in." : "rv deletes its setup."))
        for key in facts.keys { lines.append("  Your \(KeysBoard.field(key.title)) key stays in rv keys.") }
        if facts.had.isEmpty == false {
            let names = MCPAdoptText.spelledList(facts.had.map(\.displayName))
            lines += Ink.wrapped("\(names) had it before rv did. It goes from there too.", width: max(20, width - 2), maxLines: 3).map { "  " + $0 }
        }
        return lines
    }

    static func unknown(_ word: String, meant: String? = nil, ink: Ink) -> CommandFailure {
        var failure = CommandFailure(
            "  \(ink.warn(MCPFixText.triangle)) rv has no server called \(MCPDisplayedText.field(word))\n"
                + "  " + (meant.map { MCPGlance.hint("rv mcp \(MCPDisplayedText.field($0))", "if you meant that one", ink) }
                    ?? MCPGlance.hint("rv mcp", "see the ones you have", ink)))
        failure.exitCode = KeyNames.notFoundExitCode
        return failure
    }

    // MARK: Off instead

    private static func turnOff(_ name: String, environment: MCPEnvironment, steps: inout InkSteps) -> Result<Bool, CommandFailure> {
        guard MCPSwitches.update(configDirectory: environment.configDirectory, { $0.set(name, off: true, for: nil) }) else {
            return .failure(MCPAddServerText.stop("rv couldn't save that, so nothing changed", next: "rv doctor", ink: steps.ink))
        }
        for line in MCPServerRun.turnedLines(name, off: true, app: nil, still: MCPSwitches(everyone: [name]), ink: steps.ink) {
            steps.line("  " + line)
        }
        return .success(true)
    }

    // MARK: Taking it out

    private static func take(
        _ server: MCPServerDefinition, _ facts: Facts, base: MCPRun.MCPStoredConfiguration, input: MCPGlance.Input,
        environment: MCPEnvironment, rvPath: String, steps: inout InkSteps, width: Int, seams: Seams
    ) async -> Result<Bool, CommandFailure> {
        let ink = steps.ink, name = server.name, directory = environment.configDirectory
        steps.begin("Waiting for Touch ID")
        switch await MCPRun.commitRemoval(of: name, base: base, environment: environment) {
        case .failure(let failure):
            steps.finish { _ in .stopped(failure.message) }
            return .failure(CommandFailure(""))
        case .success: steps.finish { _ in .done("Touch ID") }
        }
        // Every running gateway drops it now. What is left is what rv keeps
        // about it, and what the apps' own settings still say.
        let signInDeleted = facts.signedIn && deleteSignIn(name, environment: environment)
        _ = MCPSwitches.update(configDirectory: directory) { $0.set(name, off: false, for: nil) }
        MCPHealthFile(configDirectory: directory).forget(name)
        MCPAcceptedTools(configDirectory: directory).forget(server: name)
        MCPToolPinStore(configDirectory: directory, signing: environment.approvalSigning)
            .pruneReview(configured: Set(base.configuration.servers.map(\.name)).subtracting([name]))
        let kept = keepSetup(server, directory: directory)
        let files = MCPHostFile.all(home: environment.home, project: nil, environment: environment.processEnvironment)
        let removal = MCPAdoption.takeOut(server, files: files, rvPath: rvPath, configDirectory: directory)
        steps.finish { _ in .done("\(facts.shown) is gone", detail: signInDeleted ? "sign-in deleted, no restart" : "no restart") }
        if let reach = facts.reach { steps.line("    " + ink.detail(reach)) }
        for line in leftovers(facts, signInLeft: facts.signedIn && signInDeleted == false, removal: removal, home: environment.home, ink: ink, width: width) {
            steps.line(line)
        }
        steps.line()
        var hints = facts.keys.map { ("rv keys remove \(KeysBoard.typed($0))", "if nothing else needs it") }
        hints.append(("rv mcp add \(facts.shown)", kept ? "bring it back, rv kept its setup" : "bring it back"))
        for line in MCPGlance.hints(hints, ink) { steps.line("  " + line) }
        return .success(true)
    }

    /// What is still there that the person may expect to be gone.
    private static func leftovers(
        _ facts: Facts, signInLeft: Bool, removal: MCPServerRemoval, home: URL, ink: Ink, width: Int
    ) -> [String] {
        func warn(_ text: String) -> [String] {
            Ink.wrapped(text, width: max(20, width - 6), maxLines: 3).enumerated().map {
                "  \($0.offset == 0 ? ink.warn(MCPFixText.triangle) : " ") \($0.element)"
            }
        }
        var lines: [String] = []
        if signInLeft {
            lines += warn("\(SecretsPlace.store) wouldn't delete its sign-in. rv no longer uses it.")
        }
        if facts.own.isEmpty == false {
            let names = MCPAdoptText.spelledList(facts.own.map(\.displayName))
            lines += warn("\(names) still \(facts.own.count == 1 ? "starts" : "start") \(facts.shown) without rv. Take it out in \(facts.own.count == 1 ? "its" : "their") settings.")
        }
        for path in removal.left {
            lines += warn("rv couldn't change \(MCPDisplayedText.field(MCPReview.abbreviate(path, home: home))), which still names it. Take it out there.")
        }
        return lines
    }

    /// Under the lock a running serve refreshes with, or that one could
    /// save the sign-in again.
    private static func deleteSignIn(_ name: String, environment: MCPEnvironment) -> Bool {
        let removed = Mutex(false)
        _ = environment.oauthTokens.withExclusiveLock(name) { removed.withLock { $0 = environment.oauthTokens.remove(name) } }
        return removed.withLock { $0 }
    }

    /// Kept for `rv mcp add <name>`, unless rv's checked list has it anyway.
    private static func keepSetup(_ server: MCPServerDefinition, directory: URL) -> Bool {
        let store = MCPKeptSetups(configDirectory: directory)
        if let known = MCPKnownServers.find(server.name), known.name == server.name, known.runs(server) {
            store.drop(server.name)
            return false
        }
        return store.keep(server)
    }

    // MARK: No name, or not quite

    /// Off a terminal, never a question: the exact commands.
    static func nameMissing(_ servers: [String]) -> CLIUsageError {
        guard servers.isEmpty == false else {
            return CLIUsageError("Name the server to remove. rv has none yet.", examples: [CommandVocabulary.Command.mcp.invocation])
        }
        return CLIUsageError(
            "Name the server to remove.", examples: servers.prefix(8).map { "\(command) \(MCPDisplayedText.field($0))" })
    }

    static func choose(_ servers: [String], ink: Ink) -> String? {
        CommandContext.writeStdout("\n  Which one?  " + ink.detail("↑↓ then ⏎") + "\n")
        let items = servers.map { InkPicker.Item(row: MCPDisplayedText.field($0), search: $0, preview: []) }
        return InkPicker(ink: ink).run(items).map { servers[$0] }
    }
}

extension MCPRun {
    /// mcp.json without `name`, after the owner's yes: signed first, then
    /// written, and only over the bytes that were read. A stop after
    /// signing signs those bytes again.
    static func commitRemoval(
        of name: String, base: MCPStoredConfiguration, environment: MCPEnvironment
    ) async -> Result<Void, CommandFailure> {
        let directory = environment.configDirectory
        func stillThere() -> Bool {
            guard case .success(let onDisk?) = OwnerOnlyFile.read(
                MCPConfiguration.fileURL(configDirectory: directory), maximumBytes: MCPConfiguration.maximumBytes)
            else { return false }
            return onDisk == base.bytes
        }
        let shown = MCPDisplayedText.field(name)
        do {
            _ = try await environment.ownerApprovesSigning(
                reason: "remove \(shown) from every agent", sheet: "remove \(shown) from every agent")
        } catch {
            return .failure(CommandFailure("Not approved. Nothing changed."))
        }
        guard stillThere() else {
            return .failure(CommandFailure("rv's list changed while you were asked. Nothing changed."))
        }
        var updated = base.configuration
        updated.servers.removeAll { $0.name == name }
        updated.direct.removeAll { $0 == name }
        updated.blocked.removeAll { $0 == name }
        let signature: String
        switch updated.signature(signing: environment.approvalSigning) {
        case .success(let mac): signature = mac
        case .failure: return .failure(CommandFailure("Not approved. Nothing changed."))
        }
        if case .failure(let error) = updated.write(configDirectory: directory, signature: signature) {
            let restored = base.bytes.map {
                stillThere() && MCPIntegrity.sign($0, configDirectory: directory, signing: environment.approvalSigning)
            } ?? true
            return .failure(CommandFailure(
                "Not removed: \(error.message)." + (restored ? "" : " Your servers wait until you run rv mcp fix.")))
        }
        auditOrLog(
            AuditEvent(
                time: Date(), kind: .mcpApproval, decision: .allowed, subject: name, reason: "owner removed the server",
                source: "rv mcp remove", detail: ["servers": String(updated.servers.count)]),
            configDirectory: directory)
        return .success(())
    }
}
