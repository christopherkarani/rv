import RVMicroVMCore

extension BoxGuestMachine {
    /// Whether Claude left its login in this box; nil when the guest did
    /// not say.
    package func hasClaudeLogin() async -> Bool? {
        switch await finishAsRoot(BoxClaudeLogin.checkArguments, name: "rv-login") {
        case BoxClaudeLogin.presentStatus: true
        case BoxClaudeLogin.absentStatus: false
        default: nil
        }
    }

    /// Removes Claude's login from this box, unopened. False when the guest
    /// did not say that it is gone.
    func removeClaudeLogin() async -> Bool {
        await finishAsRoot(BoxClaudeLogin.removeArguments, name: "rv-sign-out") == 0
    }

    private func finishAsRoot(_ arguments: [String], name: String) async -> Int32? {
        var command = BoxGuestCommand(name: name, arguments: arguments)
        command.account = .root
        let output = CapturedOutput()
        command.output = output
        command.errors = output
        return await finish(command)
    }
}

extension BoxHolder {
    /// `rv auth claude logout`: Claude's login goes from the box that runs.
    /// A Claude that is running in it has what it already read.
    func signOut(_ request: BoxAttachRequest, from connection: BoxConnection) async {
        guard request == .signOut else {
            connection.refuse("the request does not match this project's box")
            return
        }
        await awake()
        guard booting == nil, let machine else {
            connection.refuse("this project's box is starting or ending")
            return
        }
        guard await machine.removeClaudeLogin() else {
            connection.refuse("this project's box did not remove Claude's login")
            return
        }
        _ = connection.send(.exit(0))
        connection.shutdown()
    }
}
