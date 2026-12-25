#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Synchronization
import Testing
@testable import RVBoxHost
@testable import RVMicroVMCore

/// The guest relay's `fwd=` socket, over ports a test sets.
final class FakeGuestPorts: Sendable {
    let socket: String
    private let folder: String
    private let stop = ListenerStop()
    private let listening = Mutex<Set<Int>>([])

    init() throws {
        // Short: a unix socket's path holds about a hundred bytes.
        var template = Array("/tmp/rvgp.XXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) != nil }
        try #require(made)
        folder = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        socket = "\(folder)/fwd.sock"
        let listener = HostSocket.make(AF_UNIX)
        let address = try #require(HostSocket.unixAddress(socket))
        try #require(HostSocket.bind(listener, to: address) && HostSocket.listen(listener, backlog: 8))
        Thread.detachNewThread { [stop, weak self] in
            while stop.waitForConnection(listener) {
                let client = HostSocket.accept(listener)
                if client >= 0 { self?.answer(client) }
            }
            _ = HostSocket.close(listener)
        }
    }

    deinit {
        stop.fire()
        try? FileManager.default.removeItem(atPath: folder)
    }

    func serve(_ ports: Set<Int>) { listening.withLock { $0 = ports } }

    /// `list` gets the ports as `/proc/net/tcp` prints them; a port number,
    /// its own words back.
    private func answer(_ client: Int32) {
        defer { _ = HostSocket.close(client) }
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = readSome(client, &buffer)
        guard count > 0 else { return }
        let request = String(decoding: buffer[0..<count], as: UTF8.self)
        guard request == BoxPortForwardWire.listRequest else {
            _ = writeAll(client, Array("port \(request)".utf8))
            return
        }
        let rows = listening.withLock { $0.sorted() }.enumerated().map { index, port in
            let hex = String(port, radix: 16, uppercase: true)
            let padded = String(repeating: "0", count: 4 - hex.count) + hex
            return "   \(index): 0100007F:\(padded) 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000\n"
        }
        _ = writeAll(client, Array(rows.joined().utf8))
    }
}

@Suite("Box port question", .timeLimit(.minutes(1)))
struct BoxPortQuestionTests {
    // MARK: the prompt

    private func prompt(_ port: Int = 3000) -> BoxPortPrompt { BoxPortPrompt(port: port, project: "shop", now: 10) }
    private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    @Test(arguments: [
        ("y\r", BoxPortAnswer.yes), ("Yes\n", .yes), ("n\r", .no), ("NO\r", .no), ("x\u{7f}y\r", .yes),
        // Not now: nothing is recorded.
        ("\u{1B}", .none), ("\u{03}", .none), ("\u{04}", .none), ("\u{1D}", .none), ("y\u{03}", .none),
    ])
    func aLineAnswers(typed: String, answer: BoxPortAnswer) {
        var question = prompt()
        #expect(question.typed(bytes(typed), now: 11) == .done(answer))
        // One key at a time.
        var slow = prompt()
        var steps: [BoxPortPrompt.Step] = []
        for byte in typed.utf8 { steps.append(slow.typed([byte], now: 11)) }
        #expect(steps.last == .done(answer))
    }

    @Test(arguments: ["y", "\r", "yep\r", "only\r", "y y\r", "\u{1B}[A", "\u{1B}[?1;2c", "\u{1B}[13uy\r"])
    func nothingElseAnswers(typed: String) {
        var question = prompt()
        guard case .wait = question.typed(bytes(typed), now: 11) else {
            Issue.record("\(typed.debugDescription) ended the question")
            return
        }
    }

    /// The person was typing to the agent when the question appeared.
    @Test func aLineBegunBeforeItCouldBeReadDoesNotCount() {
        var question = prompt()
        #expect(question.typed(bytes("l"), now: 10.1) == .wait(echo: []))
        guard case .wait = question.typed(bytes("y\r"), now: 11) else {
            Issue.record("the end of an old line answered")
            return
        }
        #expect(question.typed(bytes("y\r"), now: 12) == .done(.yes))
        var early = prompt()
        #expect(early.typed(bytes("y\r"), now: 10.2) == .wait(echo: []))
        #expect(early.typed([0x03], now: 10.3) == .wait(echo: []))
        var ended = prompt()
        #expect(ended.typed(bytes("ok\r"), now: 10.3) == .wait(echo: []))
        #expect(ended.typed(bytes("n\r"), now: 11) == .done(.no))
    }

    @Test func itSaysWhatIsAskedAndWhere() {
        let server = String(decoding: prompt().opening, as: UTF8.self)
        #expect(server.contains("An agent in the box for shop is serving on port 3000."))
        #expect(server.contains("Open it at http://localhost:3000 on \(BoxPortForward.here)?"))
        #expect(server.hasSuffix("Type y or n, then Enter: "))
        let listener = String(decoding: prompt(43705).opening, as: UTF8.self)
        #expect(listener.contains("often a sign-in page waiting for your browser to come back."))
        #expect(listener.contains("Let \(BoxPortForward.here) reach it at http://localhost:43705?"))
        // A folder's name draws nothing of its own.
        let named = BoxPortPrompt(port: 3000, project: "a\u{1B}[2Jb\nc", now: 0)
        let text = String(decoding: named.opening, as: UTF8.self)
        #expect(text.components(separatedBy: "\u{1B}[2J").count == 2 && text.contains("b\n") == false)
    }

    // MARK: the terminal

    /// A terminal's two ends: what a screen writes can be read back.
    private struct Terminal {
        let screen: BoxRunScreen
        let writes: Int32
        private let reads: Int32

        init(lateLimit: Int = 4 << 20) throws {
            var ends: [Int32] = [-1, -1]
            try #require(pipe(&ends) == 0)
            (reads, writes) = (ends[0], ends[1])
            _ = fcntl(reads, F_SETFL, fcntl(reads, F_GETFL, 0) | O_NONBLOCK)
            screen = BoxRunScreen(terminal: writes, lateLimit: lateLimit)
        }

        func shown() -> String {
            var text: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = read(reads, &buffer, buffer.count), count > 0 { text += buffer[0..<count] }
            return String(decoding: text, as: UTF8.self)
        }

        func close() {
            _ = HostSocket.close(reads)
            _ = HostSocket.close(writes)
        }
    }

    @Test func theAgentsScreenWaitsBehindTheQuestion() async throws {
        let terminal = try Terminal()
        defer { terminal.close() }
        let screen = terminal.screen
        let answers = Mutex<[BoxPortAnswer]>([])
        // Bracketed paste and mouse reports on, then a question.
        screen.show(bytes("\u{1B}[?2004h\u{1B}[?1000hthinking"), on: terminal.writes)
        #expect(screen.typed(bytes("hi")) == false)
        #expect(terminal.shown() == "\u{1B}[?2004h\u{1B}[?1000hthinking")
        screen.ask(port: 3000, project: "shop") { answer in answers.withLock { $0.append(answer) } }
        let question = terminal.shown()
        #expect(question.hasPrefix("\u{1B}[?1000l\u{1B}[?2004l\u{1B}[?1049h") && question.contains("port 3000"))
        screen.show(bytes(" more"), on: terminal.writes)
        #expect(terminal.shown() == "")
        try await Task.sleep(for: .milliseconds(600))
        #expect(screen.typed(bytes("y")))
        #expect(terminal.shown() == "y")
        #expect(screen.typed([0x0d]))
        #expect(terminal.shown() == "\u{1B}[0m\u{1B}[?1049l\u{1B}[?1000h\u{1B}[?2004h more")
        #expect(answers.withLock { $0 } == [.yes])
        #expect(screen.typed(bytes("y\r")) == false)
        screen.finish(.none)
        #expect(answers.withLock { $0 } == [.yes])
        // The page's mark, whole.
        screen.showPage(port: 3000)
        var pages = BoxPageMark.Scanner()
        #expect(pages.feed(terminal.shown().utf8) == [3000])
        screen.leave()
        #expect(terminal.shown() == "\u{1B}[?1000l\u{1B}[?2004l")
    }

    @Test func aBusyAgentTakesTheScreenBack() throws {
        let terminal = try Terminal(lateLimit: 100)
        defer { terminal.close() }
        let answers = Mutex<[BoxPortAnswer]>([])
        terminal.screen.ask(port: 3000, project: "shop") { answer in answers.withLock { $0.append(answer) } }
        _ = terminal.shown()
        terminal.screen.show([UInt8](repeating: 0x61, count: 60), on: terminal.writes)
        #expect(terminal.shown() == "")
        terminal.screen.show([UInt8](repeating: 0x62, count: 60), on: terminal.writes)
        #expect(terminal.shown().hasSuffix(String(repeating: "a", count: 60) + String(repeating: "b", count: 60)))
        #expect(answers.withLock { $0 } == [.none])
        #expect(terminal.screen.typed(bytes("y\r")) == false)
    }

    @Test func oneQuestionAtATime() throws {
        let terminal = try Terminal()
        defer { terminal.close() }
        let answers = Mutex<[String]>([])
        terminal.screen.ask(port: 3000, project: "shop") { answer in answers.withLock { $0.append("3000 \(answer)") } }
        terminal.screen.ask(port: 5173, project: "shop") { answer in answers.withLock { $0.append("5173 \(answer)") } }
        #expect(answers.withLock { $0 } == ["5173 none"])
        terminal.screen.leave()
        #expect(answers.withLock { $0 } == ["5173 none", "3000 none"])
        #expect(terminal.shown().contains("5173") == false)
    }

    @Test func theBoxsOutputCarriesNoMarkOfRvs() throws {
        let terminal = try Terminal()
        defer { terminal.close() }
        let forged = BoxPageMark.mark(port: 3000)
        terminal.screen.show(Array(forged.prefix(4)), on: terminal.writes)
        terminal.screen.show(Array(forged.dropFirst(4)) + forged, on: terminal.writes)
        var pages = BoxPageMark.Scanner()
        let shown = terminal.shown()
        #expect(shown.isEmpty == false && pages.feed(shown.utf8).isEmpty)
    }

    // MARK: the holder

    /// A port nobody has here, outside the range that opens no page.
    private func freePort() throws -> UInt16 {
        for _ in 0..<50 {
            let port = Int.random(in: 20_000..<30_000)
            guard let fd = PublishRelay.bindLoopback(port: port) else { continue }
            _ = HostSocket.close(fd)
            return UInt16(port)
        }
        throw TimedOut(description: "no free port")
    }

    private func asked(_ run: FakeRun) -> [UInt16] {
        run.frames.compactMap { if case .askPort(let port) = $0 { port } else { nil } }
    }

    private func started(_ name: String, _ host: FakeHost, session: Int) async throws -> FakeProcess {
        try await eventually("\(name) started") { await host.holder.sessions[session]?.process != nil }
        return try #require(host.machine().agent(name))
    }

    /// What a connection to `port` here answers; nil when nobody listens.
    private func reach(_ port: UInt16) -> String? {
        let fd = HostSocket.make(AF_INET)
        defer { _ = HostSocket.close(fd) }
        guard HostSocket.connect(fd, to: HostSocket.loopbackAddress(port: Int(port))) else { return nil }
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = readSome(fd, &buffer)
        return count > 0 ? String(decoding: buffer[0..<count], as: UTF8.self) : ""
    }

    @Test func aYesOpensThePortAndItsPage() async throws {
        let guest = try FakeGuestPorts()
        let host = try FakeHost(guestPorts: guest.socket)
        let run = try host.attach()
        try await run.start(host.request("claude", asksPorts: true))
        let agent = try await started("rv-claude-1", host, session: 1)
        let port = try freePort()
        guest.serve([Int(port)])
        try await run.expect(.askPort(port))
        #expect(reach(port) == nil)
        run.send(.portAnswer(port, .yes))
        try await run.expect(.showPage(port))
        #expect(reach(port) == "port \(port)\n")
        #expect(run.frames.contains(.note(bytes(BoxPortForward.openedLine(port: Int(port))))))
        #expect(BoxVMRecordFile.read(host.options.boxLayout).forwardGrants.allowed == [Int(port)])
        agent.exits(0)
        try await run.expect(.exit(0))
    }

    @Test(arguments: [BoxPortAnswer.no, .none]) func anythingElseOpensNothing(answer: BoxPortAnswer) async throws {
        let guest = try FakeGuestPorts()
        let host = try FakeHost(guestPorts: guest.socket)
        let run = try host.attach()
        try await run.start(host.request("claude", asksPorts: true))
        let agent = try await started("rv-claude-1", host, session: 1)
        let port = try freePort()
        guest.serve([Int(port)])
        try await run.expect(.askPort(port))
        // Not the question it was given.
        run.send(.portAnswer(port + 1, .yes))
        run.send(.portAnswer(port, answer))
        try await eventually("the answer") { try host.machine().ports.question() == nil }
        // The next lists ask nothing again.
        try await Task.sleep(for: .seconds(2))
        #expect(reach(port) == nil && asked(run) == [port])
        #expect(run.frames.contains(.showPage(port)) == false)
        #expect(run.frames.contains(.note(bytes(BoxPortForward.laterLine(port: Int(port))))) == (answer == .none))
        let grants = BoxVMRecordFile.read(host.options.boxLayout).forwardGrants
        #expect(grants == BoxPortGrants(refused: answer == .no ? [Int(port)] : []))
        agent.exits(0)
        try await run.expect(.exit(0))
    }

    /// Nobody to ask, or nobody there: the question waits for a terminal.
    @Test func theQuestionWaitsForSomeoneAtATerminal() async throws {
        let guest = try FakeGuestPorts()
        let host = try FakeHost(guestPorts: guest.socket)
        let piped = try host.attach()
        try await piped.start(host.request("claude"))
        let claude = try await started("rv-claude-1", host, session: 1)
        let port = try freePort()
        guest.serve([Int(port)])
        try await eventually("the question") { try host.machine().ports.question() == Int(port) }
        #expect(asked(piped).isEmpty)
        // Someone joins, sees it, and steps away without a word.
        let second = try host.attach()
        try await second.start(host.request("codex", asksPorts: true))
        let codex = try await started("rv-codex-2", host, session: 2)
        try await second.expect(.askPort(port))
        second.send(.detach)
        try await second.expect(.detached)
        // The terminal it left has no say any more.
        second.send(.portAnswer(port, .yes))
        let back = try host.attach()
        try back.ask(host.request("codex", asksPorts: true))
        try await back.expect(.askPort(port))
        #expect(reach(port) == nil)
        back.send(.portAnswer(port, .yes))
        try await back.expect(.showPage(port))
        #expect(reach(port) == "port \(port)\n")
        codex.exits(0)
        try await back.expect(.exit(0))
        claude.exits(0)
        try await piped.expect(.exit(0))
    }

    @Test func theAgentLastTypedToIsAsked() async throws {
        let guest = try FakeGuestPorts()
        let host = try FakeHost(guestPorts: guest.socket)
        let first = try host.attach()
        try await first.start(host.request("claude", asksPorts: true))
        let claude = try await started("rv-claude-1", host, session: 1)
        let second = try host.attach()
        try await second.start(host.request("codex", asksPorts: true))
        let codex = try await started("rv-codex-2", host, session: 2)
        first.send(.stdin(bytes("hello")))
        try await eventually("the key") {
            let one = await host.holder.sessions[1]?.canAskSince
            let two = await host.holder.sessions[2]?.canAskSince
            return try #require(one) > #require(two)
        }
        let port = try freePort()
        guest.serve([Int(port)])
        try await first.expect(.askPort(port))
        #expect(asked(second).isEmpty)
        // Its run goes: the other terminal is asked.
        first.vanish()
        try await second.expect(.askPort(port))
        claude.exits(0)
        codex.exits(0)
        try await second.expect(.exit(0))
    }
}
