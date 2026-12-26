import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVTheme
import RVPolicy
import RVSecrets

/// `rv keep [NAME]`: keep the key on the clipboard (or piped on stdin).
/// The hook guard refuses it from an agent (`SelfProtectionGuard`).
struct Keep: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "keep",
        abstract: "Keep the key on your clipboard in rv: rv knows the provider from the key, checks it, wipes the clipboard."
    )

    @Argument(help: "Keep it under this name, replacing the value rv keeps now. Default: the provider's usual name.")
    var name: String?

    func run() async throws {
        let home = try CommandContext.requireHome(command: "keep")
        let environment = CLIProcess.environment()
        let palette = BoxInk.palette(isTerminal: CLIProcess.stdoutIsTTY(), environment: environment)
        let stdinIsTTY = CLIProcess.context?.stdinIsTTY ?? (isatty(STDIN_FILENO) == 1)
        if CLIProcess.context == nil, stdinIsTTY, KeysTerminal.current().isInteractive(),
            AgentHostMarkers.callingHosts(in: environment).isEmpty
        {
            let code = await KeyAddRun.live(KeyAddRun.Request(word: name), home: home)
            if code != 0 { throw ExitCode(code) }
            return
        }
        let outcome = await KeepRun.run(
            name: name, secrets: .live(home: home), environment: environment,
            interactive: CLIProcess.context.map { $0.stdoutIsTTY == true } ?? KeysTerminal.current().isInteractive(),
            input: stdinIsTTY ? .clipboard(.current(environment: environment)) : .stdin(KeepRun.readStdin),
            checker: .live, owner: .live, palette: palette,
            tellOwner: { word, agent in
                BoxKeyNotice.asked(
                    word, agent: agent,
                    directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
                    home: URL(fileURLWithPath: home.rawValue, isDirectory: true),
                    configDirectory: SecretsEnvironment.live(home: home).configDirectory)
            })
        let text = BoxInk.paint(outcome.text, palette: palette)
        if outcome.code == 0 { CommandContext.writeStdout(text) } else { CommandContext.writeStderr(text) }
        if outcome.code != 0 { throw ExitCode(outcome.code) }
    }
}

/// Stores one kept key the way `rv secrets add NAME` stores a well-known
/// name, after its one live call. Shared by `rv keep` and the commit
/// check's "Keep it instead?" (`LeakKeep`).
enum KeepCore {
    enum Outcome: Sendable, Equatable {
        case kept(KeyCheck?)
        /// The provider turned the key down: nothing was stored.
        case rejected(KeyCheck)
        case failed(String)
    }

    static func keep(
        _ plan: KeepPlan, value: FoundKeyValue, secrets: SecretsEnvironment, checker: KeyChecker, description: String,
        by authority: borrowing ChangeAuthority
    ) -> Outcome {
        let check = probe(for: plan, secrets: secrets).map { checker.check($0, value) }
        if case .rejected? = check, let check { return .rejected(check) }
        switch SecretsRun.set(
            name: plan.name, value: value.bytes, definition: plan.definition, agents: [],
            description: plan.replaces ? nil : description, environment: secrets, by: authority)
        {
        case .success: return .kept(check)
        case .failure(let failure): return .failed(failure.message)
        }
    }

    /// The provider's read-only call, only when it goes to the host the key
    /// will be sent to: `OPENAI_API_KEY` kept for an Azure or OpenRouter
    /// gateway is never sent to api.openai.com.
    static func probe(for plan: KeepPlan, secrets: SecretsEnvironment) -> KeyProbe? {
        guard let probe = plan.recognised?.provider.probe ?? KeyFingerprint.provider(forSecretName: plan.name)?.probe
        else { return nil }
        let host: String?
        if let definition = plan.definition {
            host = upstreamHost(definition)
        } else if case .success(let kept) = SecretsRun.configuration(secrets), let secret = kept.secret(named: plan.name) {
            host = KeepPlan.sendsTo(secret.delivery)
        } else {
            host = nil
        }
        guard let host, host.lowercased() == probe.host.lowercased() else { return nil }
        return probe
    }

    static func upstreamHost(_ definition: SecretsRun.Definition) -> String? {
        switch definition {
        case .gateway(let upstream, _, _, _, _, _): return URL(string: upstream)?.host
        case .aws(let binding): return binding.upstream.host
        case .environment: return nil
        }
    }
}

/// The owner check before rv replaces a kept key: Touch ID or the login
/// password. Keeping a new name does not ask. The terminal and agent-marker gate
/// (`KeysGate`) alone is not proof: markers can be unset and a pty faked.
struct KeepOwnerCheck: Sendable {
    enum Answer: ~Copyable, Sendable {
        case approved(OwnerApproval)
        /// The refusal line.
        case refused(String)
    }

    /// Asks the owner to approve `summary`.
    var confirm: @Sendable (String) async -> Answer

    static let live = KeepOwnerCheck { summary in
        do {
            return .approved(try await OwnerConfirmation.check(summary))
        } catch {
            return .refused("\(error)")
        }
    }

    /// `keep STRIPE_SECRET_KEY in rv (an Anthropic key at config.ts:3)`: the commit check's offer.
    static func summary(_ names: [String], origin: String) -> String {
        UserPresence.ownerSummary("keep \(names.joined(separator: ", ")) in rv (\(origin))")
    }

    /// The Touch ID sheet's words: `replace your STRIPE_SECRET_KEY key`.
    static func replaceSummary(_ name: String) -> String {
        UserPresence.ownerSummary("replace your \(DisplayedText.field(name)) key")
    }
}

/// `rv keep`, as a function of its seams: the owner gate, where the value
/// comes from, the live check and the store. Returns the text and exit code.
enum KeepRun {
    enum Input: Sendable {
        case clipboard(KeepClipboard)
        case stdin(@Sendable () -> Data?)
    }

    struct Outcome: Sendable, Equatable {
        var text: String
        var code: Int32
    }

    static func run(
        name: String?, secrets: SecretsEnvironment, environment: [String: String], interactive: Bool,
        input: Input, checker: KeyChecker, owner: KeepOwnerCheck, palette: Palette = colorOffPalette,
        tellOwner: (_ word: String, _ agent: String) -> String? = { _, _ in nil }
    ) async -> Outcome {
        let gate = KeysGate.decide(interactive: interactive, agents: AgentHostMarkers.callingHosts(in: environment))
        if case .agent(let host) = gate, let name, let title = tellOwner(name, host.rawValue) {
            return Outcome(text: KeepScreen.asked(title), code: OwnerConfirmation.refusalExitCode)
        }
        if let refusal = KeepScreen.gate(gate) { return Outcome(text: refusal, code: OwnerConfirmation.refusalExitCode) }

        let source: KeepSource
        let value: FoundKeyValue
        switch input {
        case .clipboard(let clipboard):
            source = .clipboard
            switch clipboard.read() {
            case .value(let read): value = read
            case .empty: return Outcome(text: KeepScreen.emptyClipboard, code: 1)
            case .unavailable(let why): return Outcome(text: KeepScreen.noClipboard(why), code: 1)
            }
        case .stdin(let read):
            source = .stdin
            guard let data = read().map(trimmed), data.isEmpty == false else {
                return Outcome(text: KeepScreen.refusal(.notAKey, source: .stdin), code: 1)
            }
            value = FoundKeyValue(bytes: data)
        }

        let kept: SecretsConfiguration
        switch SecretsRun.configuration(secrets) {
        case .failure(let failure): return Outcome(text: "✕ rv keys add: \(failure.message)\n", code: 1)
        case .success(let loaded): kept = loaded
        }
        let plan: KeepPlan
        switch KeepPlan.make(value: value, name: name, kept: kept) {
        case .failure(let refusal): return Outcome(text: KeepScreen.refusal(refusal, source: source), code: 1)
        case .success(let made): plan = made
        }
        var text = KeepScreen.heading(plan, source: source)
        // Only replacing a kept key checks the owner: a new name loses
        // nothing and always goes to rv's own gateway for that provider.
        var authority = ChangeAuthority.unasked(.keyCommand)
        if plan.replaces {
            switch await owner.confirm(KeepOwnerCheck.replaceSummary(plan.name)) {
            case .approved(let approval): authority = .owner(approval)
            case .refused(let why):
                return Outcome(text: text + KeepScreen.ownerRefused(why), code: OwnerConfirmation.refusalExitCode)
            }
        }
        // rv ink: the live call spins on a terminal, and the ✓ line ends
        // with its time (only in colour, so piped text stays the same).
        let who = plan.recognised?.provider.displayName
        let spinner = InkSpinner.start(
            who.map { "Checking with \($0)…" } ?? "Keeping it…", palette: palette,
            isTerminal: palette.colorsEnabled && isatty(STDERR_FILENO) == 1)
        let started = Date()
        let result = KeepCore.keep(
            plan, value: value, secrets: secrets, checker: checker, description: "kept by rv keep \(source.phrase)",
            by: authority)
        spinner.stop()
        let took = palette.colorsEnabled ? Date().timeIntervalSince(started) : nil
        switch result {
        case .rejected(let check):
            return Outcome(text: text + KeepScreen.rejected(plan.recognised, check: check), code: 1)
        case .failed(let reason):
            return Outcome(text: text + KeepScreen.notStored(plan.name, reason: reason), code: 1)
        case .kept(let check):
            var wiped: Bool?
            if case .clipboard(let clipboard) = input { wiped = clipboard.wipe(value) }
            text += KeepScreen.kept(plan, check: check, wiped: wiped, seconds: took)
            return Outcome(text: text, code: 0)
        }
    }

    /// All of stdin, trailing newlines dropped, at most 16 KiB plus one byte.
    @Sendable static func readStdin() -> Data? {
        if let context = CLIProcess.context { return context.stdinText.map { trimmed(Data($0.utf8)) } }
        let data = FileHandle.standardInput.readData(ofLength: SecretValue.maximumBytes + 1)
        return trimmed(data)
    }

    static func trimmed(_ data: Data) -> Data {
        var data = data
        while let last = data.last, last == 10 || last == 13 { data.removeLast() }
        return data
    }
}
