import RVMicroVMCore

extension BoxHolder {
    /// `rv browser` on the Mac: the person watches the box's browser, and
    /// may take over. Takes no seat and boots nothing.
    func watchBrowser(_ request: BoxAttachRequest, from connection: BoxConnection) async {
        guard request.project == options.project else {
            connection.refuse("the request does not match this project's box")
            return
        }
        await awake()
        guard case .warm(_) = core.warmth, let machine else {
            connection.refuse("no agent runs in this box now")
            return
        }
        guard let browser = machine.browser else {
            connection.refuse(BoxBrowser.missingLine)
            return
        }
        _ = connection.send(.started)
        browser.attach(connection)
    }
}
