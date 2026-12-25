#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import RVPresentation

/// The sign-in half of an agent API-key login (piece 3.1): the key comes
/// from rv's own environment or a hidden prompt. rv never reads an agent's
/// login files or Keychain entries, and never takes a Claude login: Claude
/// signs itself in inside the box (`BoxClaudeLogin`).
enum LoginAgentSignIn {
    enum Step: Equatable {
        /// Take the value from stdin or the hidden prompt now.
        case prompt
        /// The value came from rv's own environment.
        case imported(value: Data, origin: String)
        case refuse(String)
    }

    /// What to do, decided from the recipe and the terminal alone.
    static func step(
        _ recipe: AgentLoginRecipe, readStdin: Bool, atTerminal: Bool, variables: [String: String]
    ) -> Step {
        switch recipe.signIn {
        case .insideBox:
            return .refuse(ClaudeSignInWords.loginRefusal)
        case .apiKey:
            if readStdin { return .prompt }
            if let found = LoginAcquire.agentValue(recipe, variables: variables) {
                return .imported(value: found.value, origin: found.origin)
            }
            return .prompt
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
        prompt: () -> Data?, say: (String) -> Void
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
}
