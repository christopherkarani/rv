#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation

/// The sign-in half of an agent login (piece 3.1): the agent's own sign-in
/// runs in the user's terminal, and rv takes the value at a hidden prompt.
/// rv never reads the agent's login files or Keychain entries.
enum LoginAgentSignIn {
    enum Step: Equatable {
        /// Take the value from stdin or the hidden prompt now.
        case prompt
        /// The value came from rv's own environment.
        case imported(value: Data, origin: String)
        /// Run the agent's command in this terminal first, then prompt.
        case runThenPrompt(executable: String, arguments: [String])
        case refuse(String)
    }

    /// What to do, decided from the recipe and the terminal alone.
    static func step(
        _ recipe: AgentLoginRecipe, readStdin: Bool, atTerminal: Bool, variables: [String: String]
    ) -> Step {
        if readStdin { return .prompt }
        switch recipe.signIn {
        case .apiKey:
            if let found = LoginAcquire.agentValue(recipe, variables: variables) {
                return .imported(value: found.value, origin: found.origin)
            }
            return .prompt
        case .printedToken(let executable, let arguments):
            guard atTerminal else {
                return .refuse(
                    "\(recipe.displayName) signs in in a browser, which needs a terminal; run `\(executable) "
                        + "\(arguments.joined(separator: " "))` yourself and pipe the token to `rv login connect "
                        + "\(recipe.agent.rawValue) --stdin`")
            }
            return .runThenPrompt(executable: executable, arguments: arguments)
        }
    }

    /// The value checked against the recipe, or why it was refused. Never echoes the value.
    static func accept(_ data: Data, recipe: AgentLoginRecipe) -> Result<Data, CommandFailure> {
        guard let text = String(data: data, encoding: .utf8), let value = recipe.acceptedValue(text) else {
            let shape = recipe.valuePrefix.map { " (it starts with \($0))" } ?? ""
            return .failure(CommandFailure("that does not look like a \(recipe.displayName) credential\(shape); nothing was stored"))
        }
        return .success(Data(value.utf8))
    }

    /// Runs the whole sign-in. `prompt` reads the value (hidden on a terminal).
    static func acquire(
        _ recipe: AgentLoginRecipe, readStdin: Bool, atTerminal: Bool, variables: [String: String],
        run: (String, [String]) -> Int32? = runInTerminal, prompt: () -> Data?, say: (String) -> Void
    ) -> Result<(value: Data, origin: String), CommandFailure> {
        switch step(recipe, readStdin: readStdin, atTerminal: atTerminal, variables: variables) {
        case .refuse(let reason):
            return .failure(CommandFailure(reason))
        case .imported(let value, let origin):
            return accept(value, recipe: recipe).map { (value: $0, origin: origin) }
        case .prompt:
            if readStdin == false, case .apiKey = recipe.signIn { say(recipe.signInIntro + "\n") }
            guard let data = prompt() else { return .failure(CommandFailure("no value was entered; nothing was stored")) }
            return accept(data, recipe: recipe).map { (value: $0, origin: "pasted") }
        case .runThenPrompt(let executable, let arguments):
            say(recipe.signInIntro + "\n")
            guard let status = run(executable, arguments) else {
                return .failure(CommandFailure("\(executable) is not on your PATH; install it, then run this again"))
            }
            guard status == 0 else {
                return .failure(CommandFailure("`\(executable) \(arguments.joined(separator: " "))` did not finish (exit \(status)); nothing was stored"))
            }
            say("Paste the token \(executable) printed.\n")
            guard let data = prompt() else { return .failure(CommandFailure("no token was entered; nothing was stored")) }
            return accept(data, recipe: recipe).map {
                (value: $0, origin: "signed in with \(executable) \(arguments.joined(separator: " "))")
            }
        }
    }

    /// Where to look for the agent's command: the absolute `PATH` entries,
    /// then the usual install folders. A relative entry (`.`, an empty one,
    /// `node_modules/.bin`) would resolve against the project folder, so a
    /// command planted there would run outside the box: it is skipped.
    static func searchDirectories(path: String) -> [String] {
        path.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
    }

    /// The agent's own command with this terminal's stdio. Nil when it is not on PATH.
    static func runInTerminal(_ executable: String, _ arguments: [String]) -> Int32? {
        let variables = ProcessInfo.processInfo.environment
        let searched = searchDirectories(path: variables["PATH"] ?? "")
        guard let path = searched.lazy.map({ ($0 as NSString).appendingPathComponent(executable) })
            .first(where: { access($0, X_OK) == 0 })
        else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = variables
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
