import RVMCP

/// What a person reads when `rv mcp connect` can't sign in: what happened,
/// why, and the one thing to do next. `MCPOAuthError.message` is for logs.
enum MCPSignInText {
    struct Stop: Equatable {
        var what: String
        var detail: [String]
        var label: String?
        var commands: [String]
        /// Why, for `rv mcp add`, which says it in one line of its own.
        var cause = MCPOAuthError.Cause.tryAgain
    }

    /// `Nobody signed in, so nothing was added.`: the one line `rv mcp add`
    /// stops with. `title` is the server as people say it.
    static func notAdded(_ title: String, address: String?, _ cause: MCPOAuthError.Cause) -> String {
        switch cause {
        case .notFinished: "No sign-in came back from your browser. Nothing was added."
        case .unreachable: "\(address ?? title) doesn't answer. Nothing was added."
        case .tryAgain: "\(title) didn't sign you in. Nothing was added."
        case .notNeeded, .serverSetup, .splitSignIn, .needsClientID: "rv can't sign in to \(title). Nothing was added."
        }
    }

    static func stop(_ server: String, _ error: MCPOAuthError) -> Stop {
        var stop = words(server, error)
        stop.cause = error.cause
        return stop
    }

    private static func words(_ server: String, _ error: MCPOAuthError) -> Stop {
        let name = MCPDisplayedText.field(server)
        let what = "Couldn't sign in to \(name)"
        let again = (label: "To try again:", commands: ["rv mcp fix \(name)"])
        let off = (label: "To stop using it until then:", commands: ["rv mcp \(name) off"])
        switch error.cause {
        case .notNeeded:
            return Stop(what: "No sign-in needed: \(name) works without one", detail: [], label: "To see it:", commands: ["rv mcp \(name)"])
        case .splitSignIn(let page, let sentTo):
            return Stop(
                what: what,
                detail: [
                    "You would sign in on \(MCPDisplayedText.field(page)), but \(MCPDisplayedText.field(sentTo)) would receive the sign-in",
                    "A fake server can steal an account that way, so rv stopped. Nothing was shared",
                    "Only the people who run \(name) can change this",
                ],
                label: off.label, commands: off.commands)
        case .serverSetup:
            return Stop(
                what: what,
                detail: [
                    "Its sign-in isn't set up the way rv needs: \(MCPDisplayedText.field(error.message))",
                    "Nothing was shared. Only the people who run \(name) can change this",
                ],
                label: off.label, commands: off.commands)
        case .needsClientID:
            return Stop(
                what: what,
                detail: ["It signs in only apps it knows, and it doesn't know rv. If it gave you a client ID, rv can use that"],
                label: "To sign in with it:", commands: ["rv mcp connect \(name) --client-id <id>"])
        case .tryAgain, .unreachable, .notFinished:
            return Stop(
                what: what, detail: [MCPDisplayedText.field(error.message)], label: again.label, commands: again.commands)
        }
    }
}
