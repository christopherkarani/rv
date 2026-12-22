import RVMCP

/// What a person reads when `rv mcp connect` can't sign in: what happened,
/// why, and the one thing to do next. `MCPOAuthError.message` is for logs.
enum MCPSignInText {
    struct Stop: Equatable {
        var what: String
        var detail: [String]
        var label: String?
        var commands: [String]
    }

    static func stop(_ server: String, _ error: MCPOAuthError) -> Stop {
        let name = MCPDisplayedText.field(server)
        let what = "Couldn't sign in to \(name)"
        let again = (label: "To try again:", commands: ["rv mcp connect \(name)"])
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
        case .tryAgain:
            return Stop(
                what: what, detail: [MCPDisplayedText.field(error.message)], label: again.label, commands: again.commands)
        }
    }
}
