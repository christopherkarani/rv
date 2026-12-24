import Foundation
import RVFileStore
import RVIsolation
import RVSecrets

/// `rv claude|codex|agy` takes the user's existing GitHub login the way
/// it takes their MCP servers (zero setup, decided 2026-12-09): when rv
/// holds no GitHub login and gh on the Mac is signed in (or GH_TOKEN /
/// GITHUB_TOKEN is set), the login is stored as `rv auth github login`
/// would, so git and gh in the box get their stand-ins. `rv auth logout
/// github` leaves a marker so it is never taken again until the user
/// connects it themselves.
enum BoxGitHubPickup {
    static let declinedFileName = "box-github-declined"

    enum Step: Equatable {
        case nothing
        case take
    }

    static func step(held: Bool, declined: Bool) -> Step {
        held || declined ? .nothing : .take
    }

    static func declinedURL(configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent(declinedFileName, isDirectory: false)
    }

    static func isDeclined(configDirectory: URL) -> Bool {
        FileManager.default.fileExists(atPath: declinedURL(configDirectory: configDirectory).path)
    }

    /// Called by `rv auth github logout`.
    static func markDeclined(configDirectory: URL) {
        _ = OwnerOnlyFile.write(Data("logged out with rv auth github logout\n".utf8), to: declinedURL(configDirectory: configDirectory))
    }

    /// Called by `rv auth github login`.
    static func clearDeclined(configDirectory: URL) {
        try? FileManager.default.removeItem(at: declinedURL(configDirectory: configDirectory))
    }

    /// Stores the login when there is one to take. Never fails the launch.
    static func run(environment: SecretsEnvironment, home: URL, say: (String) -> Void) {
        guard case .success(let configuration) = SecretsRun.configuration(environment),
            let provider = LoginProvider.named("github"),
            step(held: configuration.secret(named: provider.secretName) != nil,
                declined: isDeclined(configDirectory: environment.configDirectory)) == .take,
            let acquired = LoginAcquire.value(provider: provider, home: home, variables: ProcessInfo.processInfo.environment)
        else { return }
        switch LoginRun.connect(provider: "github", value: acquired.value, origin: acquired.origin, environment: environment) {
        case .success:
            say("  ✓ GitHub from your \(acquired.origin.replacingOccurrences(of: "imported from ", with: "")) · git and gh in boxes use it\n")
        case .failure(let failure):
            say("  ◐ GitHub not connected (\(failure.message)) · rv auth github login\n")
        }
    }
}
