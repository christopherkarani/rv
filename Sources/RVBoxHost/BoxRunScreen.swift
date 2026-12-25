import Dispatch
import RVMicroVMCore
import Synchronization

/// What goes to the person's terminal, in order: the agent's output and
/// rv's lines, or a question while those wait.
struct BoxRunStream: Sendable {
    enum Write: Equatable, Sendable {
        case bytes([UInt8], fd: Int32)
        case line(String)
    }

    private let terminal: Int32
    /// Past this many waiting bytes a question gives way.
    private let limit: Int
    /// The agent's terminal modes, so leaving its screen turns them off.
    private var modes = BoxTerminalModes()
    private var marks = BoxPageMark.Guard()
    /// What came while a question is up; nil without one.
    private var late: [Write]?
    private var lateBytes = 0

    init(terminal: Int32, limit: Int) {
        self.terminal = terminal
        self.limit = limit
    }

    var asking: Bool { late != nil }
    /// Too much waits behind the question.
    var full: Bool { asking && lateBytes > limit }
    /// Turns the agent's modes off.
    var leaving: Write { .bytes(modes.leaving, fd: terminal) }

    /// The agent's output, or a line of rv's: now, or after the question.
    mutating func take(_ write: Write) -> [Write] {
        var write = write
        if case .bytes(let bytes, let fd) = write { write = .bytes(marks.pass(bytes), fd: fd) }
        guard late == nil else {
            late?.append(write)
            if case .bytes(let bytes, _) = write { lateBytes += bytes.count }
            return []
        }
        return [shown(write)]
    }

    mutating func ask(_ opening: [UInt8]) -> [Write] {
        late = []
        lateBytes = 0
        return [leaving, .bytes(opening, fd: terminal)]
    }

    /// The agent's screen again, then what waited.
    mutating func resume() -> [Write] {
        let waited = late ?? []
        late = nil
        let screen = Write.bytes(BoxPortPrompt.closing + modes.restoring, fd: terminal)
        return [screen] + waited.map { shown($0) }
    }

    private mutating func shown(_ write: Write) -> Write {
        if case .bytes(let bytes, terminal) = write { modes.feed(bytes) }
        return write
    }
}

/// The person's terminal during a box run: the agent has it, and now and
/// then a port question of rv's (``BoxPortPrompt``) for itself.
final class BoxRunScreen: Sendable {
    private struct Question {
        let id: UInt64
        var prompt: BoxPortPrompt
        let answered: @Sendable (BoxPortAnswer) -> Void
    }

    /// Held while its writes go out, so the agent's output and a question
    /// never mix.
    private let stream: Mutex<BoxRunStream>
    /// Apart from `stream`: a key never waits behind a slow terminal.
    private let question = Mutex<(last: UInt64, open: Question?)>((0, nil))
    private let terminal: Int32
    private let origin = ContinuousClock.now

    init(terminal: Int32, lateLimit: Int = 4 << 20) {
        self.terminal = terminal
        stream = Mutex(BoxRunStream(terminal: terminal, limit: lateLimit))
    }

    private var now: Double {
        let elapsed = (ContinuousClock.now - origin).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    private func put(_ writes: (inout BoxRunStream) -> [BoxRunStream.Write]) {
        stream.withLock { writes(&$0).forEach(Self.put) }
    }

    private static func put(_ write: BoxRunStream.Write) {
        switch write {
        case .bytes(let bytes, let fd): _ = bytes.isEmpty || writeAll(fd, bytes)
        case .line(let line): report(line)
        }
    }

    // MARK: The agent's

    func show(_ bytes: [UInt8], on fd: Int32) {
        put { $0.take(.bytes(bytes, fd: fd)) }
        if stream.withLock({ $0.full }) { finish(.none) }
    }

    /// One of rv's lines, after a question that is up.
    func say(_ line: String) { put { $0.take(.line(line)) } }

    /// Off the agent's alternate screen and mouse modes, so the shell is not
    /// left under its last frame.
    func leave() {
        finish(.none)
        put { [$0.leaving] }
    }

    /// Has `rv` show the page of a port that just opened.
    func showPage(port: Int) { put { _ in [.bytes(BoxPageMark.mark(port: port), fd: terminal)] } }

    // MARK: rv's question

    /// `answered` hears once, `.none` when the question ends without one.
    /// One question at a time: another gets `.none` at once.
    func ask(port: Int, project: String, answered: @escaping @Sendable (BoxPortAnswer) -> Void) {
        guard stream.withLock({ $0.asking }) == false else {
            answered(.none)
            return
        }
        let prompt = BoxPortPrompt(port: port, project: project, now: now)
        put { $0.ask(prompt.opening) }
        // Only now, on its screen, can it end.
        let id = question.withLock { question -> UInt64 in
            question.last += 1
            question.open = Question(id: question.last, prompt: prompt, answered: answered)
            return question.last
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + BoxPortPrompt.seconds) { [weak self] in
            self?.finish(.none, id: id)
        }
    }

    /// False without a question: the keys are the agent's.
    func typed(_ bytes: [UInt8]) -> Bool {
        switch question.withLock({ $0.open?.prompt.typed(bytes, now: now) }) {
        case nil:
            return false
        case .wait(let echo)?:
            put { $0.asking ? [.bytes(echo, fd: terminal)] : [] }
        case .done(let answer)?:
            finish(answer)
        }
        return true
    }

    /// Ends the question that is up (`id`: only that one).
    func finish(_ answer: BoxPortAnswer, id: UInt64? = nil) {
        let ended = question.withLock { question -> Question? in
            guard let open = question.open, id == nil || open.id == id else { return nil }
            question.open = nil
            return open
        }
        guard let ended else { return }
        put { $0.resume() }
        ended.answered(answer)
    }
}
