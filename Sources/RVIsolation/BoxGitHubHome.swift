import Foundation
import RVSecrets

extension BoxGitHubAPI {
    /// gh's files in the box home, both rv-owned (rewritten every launch,
    /// so a stand-in from an earlier launch never lingers):
    /// - `config.yml`: version 1 (gh skips its account migration), https
    ///   for git, telemetry off, and the relay socket for every request.
    /// - `hosts.yml`: the stand-in as github.com's token.
    static func files(placeholder: String, socket: String) -> [BoxHomeFile] {
        let config = """
            # Written by rv for every box launch; changes here do not last.
            version: "1"
            git_protocol: https
            telemetry: disabled
            http_unix_socket: \(socket)

            """
        let hosts = """
            # Written by rv for every box launch. The token is a stand-in:
            # rv's gateway swaps in your GitHub login, which stays on the Mac.
            github.com:
                oauth_token: \(placeholder)
                git_protocol: https

            """
        return [
            BoxHomeFile(path: ".config/gh/config.yml", contents: Data(config.utf8)),
            BoxHomeFile(path: ".config/gh/hosts.yml", contents: Data(hosts.utf8)),
        ]
    }
}
