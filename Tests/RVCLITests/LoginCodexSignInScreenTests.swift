import Foundation
import RVTheme
import Testing
@testable import RVCLI

/// N07: the first `rv codex` sign-in shows rv ink, never Codex's wall.
@Suite("Codex sign-in screen")
struct LoginCodexSignInScreenTests {
    /// What `codex login` 0.174 prints to stderr (`cli/src/login.rs`,
    /// `print_login_server_start`), then on success.
    static let codexWall = """
        Starting local login server on http://localhost:1455.
        If your browser did not open, navigate to this URL to authenticate:

        https://auth.openai.com/oauth/authorize?response_type=code&client_id=app_EMoamEEZ73f0CkXaXp7hrann&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&scope=openid%20profile%20email%20offline_access&code_challenge=abc&code_challenge_method=S256&state=xyz

        On a remote or headless machine? Use `codex login --device-auth` instead.
        Successfully logged in

        """
    static let address =
        "https://auth.openai.com/oauth/authorize?response_type=code&client_id=app_EMoamEEZ73f0CkXaXp7hrann&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&scope=openid%20profile%20email%20offline_access&code_challenge=abc&code_challenge_method=S256&state=xyz"

    @Test func findsTheSignInAddressInCodexsOutput() {
        #expect(LoginCodexSignInScreen.signInURL(in: Self.codexWall) == Self.address)
        #expect(LoginCodexSignInScreen.signInURL(in: "Starting local login server on http://localhost:1455.\n") == nil)
        #expect(LoginCodexSignInScreen.signInURL(in: "https://\n") == nil)
        #expect(LoginCodexSignInScreen.signInURL(in: "see https://a.example/x for more\n") == nil, "a whole line only")
        #expect(LoginCodexSignInScreen.signInURL(in: "https://a.example/\u{1B}]8;;x\n") == nil, "no escapes")
    }

    @Test func theFallbackIsOneGreyLine() {
        let plain = LoginCodexSignInScreen.fallbackLine(Self.address, palette: colorOffPalette)
        #expect(plain == "If the browser didn't open: \(Self.address)\n")
        let colour = Palette(for: ColorCapability(colorsEnabled: true))
        let grey = LoginCodexSignInScreen.fallbackLine(Self.address, palette: colour)
        #expect(grey.hasPrefix(colour.silver))
        #expect(grey.filter { $0 == "\n" }.count == 1)
    }

    @Test func theSignedInLineReadsAsApproved() {
        #expect(BoxFrontDoorLines.signedInLine("ChatGPT", seconds: 14.2, palette: colorOffPalette).hasPrefix("✓ Signed in to ChatGPT"))
        #expect(BoxFrontDoorLines.signedInLine("ChatGPT", seconds: 14.2, palette: colorOffPalette).hasSuffix("[14s]\n"))
    }

    @Test func aFailureShowsCodexsLastLinesFielded() {
        let lines = LoginCodexSignInScreen.failureLines("Error logging in: port 1455 in use\u{1B}[2J\n\n", palette: colorOffPalette)
        #expect(lines == "  Error logging in: port 1455 in use\\u001b[2J\n")
        let many = (1...30).map { "line \($0)" }.joined(separator: "\n")
        let shown = LoginCodexSignInScreen.failureLines(many, palette: colorOffPalette)
        #expect(shown.split(separator: "\n").count == LoginCodexSignInScreen.shownLines)
        #expect(shown.hasSuffix("  line 30\n"))
        #expect(LoginCodexSignInScreen.failureLines("\n \n", palette: colorOffPalette).isEmpty)
    }

    /// A stand-in `codex` that prints the 0.174 wall: on success only the
    /// fallback line reaches the person; on failure Codex's words do too.
    @Test func codexsWallNeverReachesTheTerminalOnSuccess() throws {
        let wall = Self.codexWall.replacingOccurrences(of: "'", with: "")
        var said: [String] = []
        let status = LoginCodexSignInScreen.run(
            path: "/bin/sh", arguments: ["-c", "printf '%s' '\(wall)' >&2; exit 0"], environment: [:],
            palette: colorOffPalette, say: { said.append($0) })
        #expect(status == 0)
        #expect(said == ["If the browser didn't open: \(Self.address)\n"])

        said = []
        let failed = LoginCodexSignInScreen.run(
            path: "/bin/sh", arguments: ["-c", "echo 'Error logging in: denied' >&2; exit 1"], environment: [:],
            palette: colorOffPalette, say: { said.append($0) })
        #expect(failed == 1)
        #expect(said.joined() == "  Error logging in: denied\n")
        said = []
        let stopped = LoginCodexSignInScreen.run(
            path: "/bin/sh", arguments: ["-c", "printf '%s' '\(wall)' >&2; kill -INT $$"], environment: [:],
            palette: colorOffPalette, say: { said.append($0) })
        #expect(stopped == 130)
        #expect(said == ["If the browser didn't open: \(Self.address)\n"], "Ctrl-C: no wall")
        #expect(LoginCodexSignInScreen.run(
            path: "/nonexistent/codex", arguments: [], environment: [:], palette: colorOffPalette, say: { _ in }) == nil)
    }
}
