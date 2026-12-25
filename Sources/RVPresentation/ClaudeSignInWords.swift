/// What rv says about Claude's own sign-in in boxes, which every box on this
/// host shares.
package enum ClaudeSignInWords {
    #if os(macOS)
    private static let host = "this Mac"
    #else
    private static let host = "this machine"
    #endif

    /// The `→` line under the ready line when Claude will ask to sign in.
    package static let hint = "Claude will ask you to sign in, once. Every box on \(host) shares it."

    /// Why `rv auth claude login` takes nothing.
    package static let loginRefusal =
        "Claude signs in inside the box: run rv claude and sign in when Claude asks, once for every box on \(host). "
        + "rv never holds Claude logins"

    package static let nothingThere = "No Claude login was in rv's boxes."

    package static let signedOut = "Signed out of Claude in every box (rv deleted the login without opening it)."
}
