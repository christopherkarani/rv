import RVMCP
import Testing
@testable import RVCLI

@Suite("rv mcp connect, when it can't sign in")
struct MCPSignInTextTests {
    private func text(_ cause: MCPOAuthError.Cause, _ message: String = "") -> String {
        let stop = MCPSignInText.stop("figma", MCPOAuthError(message, cause: cause))
        return CLIErrorLine.text(stop.what, label: stop.label, commands: stop.commands, detail: stop.detail)
    }

    @Test func aSplitSignInSaysWhereItWouldGo() {
        #expect(text(.splitSignIn(page: "www.figma.com", sentTo: "api.figma.com")) == """
            ✕ Couldn't sign in to figma.

              You would sign in on www.figma.com, but api.figma.com would receive the sign-in.
              A fake server can steal an account that way, so rv stopped. Nothing was shared.
              Only the people who run figma can change this.

              To stop using it until then:
                rv mcp figma off

            """)
    }

    @Test func everyOtherStopHasOneNextStep() {
        #expect(text(.tryAgain, "no sign-in arrived within 300 seconds").contains("rv mcp connect figma"))
        #expect(text(.needsClientID).contains("rv mcp connect figma --client-id <id>"))
        #expect(text(.serverSetup, "x").contains("rv mcp figma off"))
        #expect(text(.notNeeded).contains("figma works without one"))
    }
}
