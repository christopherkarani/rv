import RVMicroVMCore

/// Asking about a box port on Linux: no dialog, so the question goes to the
/// terminal of an agent in the box, one terminal at a time.
extension BoxHolder {
    /// Puts the open question to the agent the person last typed to. With
    /// nobody at a terminal it waits until someone comes back to one.
    func putPortQuestion() {
        guard portAsked == nil, let machine, let port = machine.ports.question().flatMap(UInt16.init(exactly:)) else { return }
        let last = sessions.values.compactMap { session in session.canAskSince.map { (session: session, since: $0) } }
            .max { $0.since < $1.since }
        guard let session = last?.session, session.askPort(port) else { return }
        portAsked = (session.id, port)
    }

    /// What the person at `connection`'s terminal said; nothing counts but
    /// an answer to the question that terminal was given.
    func portAnswered(_ port: UInt16, _ answer: BoxPortAnswer, from connection: BoxConnection) async {
        guard let asked = portAsked, asked.port == port, owners[ObjectIdentifier(connection)] == asked.session,
            let session = sessions[asked.session], let machine
        else { return }
        portAsked = nil
        await session.redrawAfterQuestion()
        if answer == .none { connection.note(BoxPortForward.laterLine(port: Int(port))) }
        if machine.ports.answered(Int(port), answer) { _ = connection.send(.showPage(port)) }
    }

    /// Session `id` lost its terminal: a question there goes to another.
    func portQuestionLeft(_ id: Int) {
        guard portAsked?.session == id else { return }
        portAsked = nil
        putPortQuestion()
    }
}
