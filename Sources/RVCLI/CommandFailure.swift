struct CommandFailure: Error, Equatable, ExpressibleByStringInterpolation {
    let message: String
    /// 1, or `ConfigChangeRefusal.exitCode` when the change was refused at the write.
    var exitCode: Int32 = 1
    /// A browser sign-in that failed, for the screen that says what to do.
    var signIn: MCPSignInText.Stop?

    init(_ message: String, exitCode: Int32 = 1) {
        self.message = message
        self.exitCode = exitCode
    }

    init(stringLiteral value: String) {
        message = value
    }
}
