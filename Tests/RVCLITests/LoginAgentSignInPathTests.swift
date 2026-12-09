import Testing
@testable import RVCLI

/// A relative PATH entry resolves against the project folder, so a planted
/// `claude` there would run outside the box at first sign-in.
@Suite("Login agent sign-in PATH search")
struct LoginAgentSignInPathTests {
    @Test func skipsRelativePathEntries() {
        let searched = LoginAgentSignIn.searchDirectories(path: ".:node_modules/.bin:/usr/bin::bin:/opt/x/")
        #expect(searched == ["/usr/bin", "/opt/x/", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"])
    }
}
