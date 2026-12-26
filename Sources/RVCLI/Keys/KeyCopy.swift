#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Foundation
import RVHistory
import RVIsolation
import RVPolicy
import RVSecrets
import RVTheme

/// `c` on a key's page: the value goes to the owner's clipboard after Touch
/// ID, and off it a minute later. It is never printed. While it is there
/// any app on this Mac could read it, which the approved page says.
enum KeyCopy {
    static let seconds = 60

    /// The keys of a service that hold a value of their own, as the person
    /// tells them apart: `Test` and `Live`, else their names.
    static func choices(_ secrets: [SecretDefinition]) -> [(title: String, secret: SecretDefinition)] {
        var seen = Set<String>()
        let own = secrets.filter { seen.insert(KeyFacts.item($0)).inserted }
        let paired = own.contains { KeyPair.isLive($0.name) }
        return own.map { (paired ? (KeyPair.isLive($0.name) ? "Live" : "Test") : KeysBoard.field($0.name), $0) }
    }

    /// The line to show afterwards. `waiting` shows words while the sheet
    /// is up, or clears the screen when it is given none.
    static func run(
        _ id: String, _ state: KeysWordsRun.State, secrets: SecretsEnvironment, ink: Ink, clipboard: KeepClipboard? = nil,
        confirm: (String) async throws -> OwnerApproval = { try await OwnerConfirmation.check($0) },
        wiper: (FoundKeyValue) -> Bool = KeyClipboardWipe.start, waiting: (String?) -> Void, ask: (InkChoice) -> Int
    ) async -> String {
        guard let (service, mine) = KeysWordsRun.kept(id, in: state.secrets) else { return ink.detail("rv no longer keeps it.") }
        guard service.id != "chatgpt" else { return ink.detail("A sign-in can't be copied.") }
        guard service.id != KeyAddAWS.service else { return ink.detail("An AWS key is two halves, so it can't be copied.") }
        let choices = choices(mine)
        var picked = choices.first
        if choices.count > 1 {
            let answer = ask(InkChoice(ink: ink, question: "Copy which one?", answers: choices.map(\.title) + ["none"]))
            picked = choices.indices.contains(answer) ? choices[answer] : nil
        }
        guard let secret = picked?.secret else { return ink.detail("Nothing changed.") }
        waiting(KeysPromptStyle.platform.asksFirst ? nil : ink.detail("Waiting for \(OwnerAuthWording.short)"))
        let how: String
        do {
            how = try await confirm(UserPresence.ownerSummary("copy your \(KeysBoard.field(service.title)) key")).checked
        } catch {
            let why = ink.detail(KeyOwnerSteps.why(error))
            return KeyOwnerSteps.repair(error).map { why + "  " + ink.command($0) } ?? why
        }
        let release = SecretRelease(resolver: secrets.resolver, managed: secrets.managed, now: secrets.now)
        guard case .success(let value) = release.readSource(secret.source, named: secret.name) else {
            return "\(ink.warn(KeysBoard.triangle)) rv couldn't read it from \(SecretsPlace.store)"
        }
        let copied = FoundKeyValue(bytes: Data(value.revealed()))
        let board = clipboard ?? .current(environment: CLIProcess.environment())
        // Without something to wipe it, it never goes there.
        guard board.write(copied) else { return "\(ink.warn(KeysBoard.triangle)) rv couldn't reach the clipboard" }
        guard wiper(copied) else {
            _ = board.read()
            _ = board.wipe(copied)
            return "\(ink.warn(KeysBoard.triangle)) Not copied: rv couldn't make sure it is wiped again"
        }
        AuditLog.append(
            AuditEvent(
                time: secrets.now(), kind: .secretUse, decision: .info, subject: secret.name, source: "rv-keys",
                detail: ["event": "copied", "authorized_by": how]),
            configDirectory: secrets.configDirectory)
        return "\(ink.done) Copied. rv wipes it in \(seconds) seconds."
    }
}

/// The wait behind `c`, in a process of its own so the key leaves the
/// clipboard on time though the screen was closed. It is handed the value
/// on standard input, never as an argument, and empties the clipboard only
/// while that value is still on it.
struct KeyClipboardWipe: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wipe-clipboard", abstract: "Internal: takes a copied key off the clipboard after a minute.", shouldDisplay: false)

    func run() throws {
        // Closing the terminal must not leave the key behind.
        signal(SIGHUP, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        guard isatty(STDIN_FILENO) == 0, let bytes = try FileHandle.standardInput.read(upToCount: SecretValue.maximumBytes),
            bytes.isEmpty == false
        else { return }
        let value = FoundKeyValue(bytes: bytes), clipboard = KeepClipboard.current(environment: CLIProcess.environment())
        // macOS wipes only what was there at the last read.
        guard case .value(value) = clipboard.read() else { return }
        Thread.sleep(forTimeInterval: TimeInterval(KeyCopy.seconds))
        _ = clipboard.wipe(value)
    }

    /// False when it could not be started.
    static func start(_ value: FoundKeyValue) -> Bool {
        guard let rv = Bundle.main.executableURL else { return false }
        let process = Process(), input = Pipe()
        process.executableURL = rv
        process.arguments = ["keys", "wipe-clipboard"]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: value.bytes)
            try input.fileHandleForWriting.close()
            return true
        } catch { return false }
    }
}
