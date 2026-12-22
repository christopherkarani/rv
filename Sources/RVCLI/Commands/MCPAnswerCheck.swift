#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMCP
import Synchronization
import enum RVDomain.PathText

/// Whether a server answers, asked the way an app asks it: `rv mcp serve
/// --server NAME` as a child, `initialize`, then its tools. Nothing a
/// tool does is called. Used by `rv mcp fix` and `rv mcp add`, so "it
/// works" is something rv saw and not a guess from a config file.
enum MCPAnswer: Equatable, Sendable {
    case answers(tools: Int)
    /// Its command is Docker's, and Docker did not run it.
    case needsDocker
    /// The provider refused the stored sign-in, or there is none.
    case needsSignIn
    /// Why, in the owner's words (the last thing serve said).
    case silent(String)

    var isAnswering: Bool { if case .answers = self { true } else { false } }
}

struct MCPAnswerCheck: Sendable {
    /// The rv the check runs (this one).
    var executable: String
    /// A first `npx` or `uvx` start downloads its package, so this is long.
    var timeout: TimeInterval = 60

    /// Every server at once; `each` hears each answer as it comes.
    func run(
        _ servers: [MCPServerDefinition], each: @escaping @Sendable (String, MCPAnswer) -> Void = { _, _ in }
    ) async -> [String: MCPAnswer] {
        await withTaskGroup(of: (String, MCPAnswer).self) { group in
            for server in servers {
                group.addTask {
                    let answer = await withCheckedContinuation { (done: CheckedContinuation<MCPAnswer, Never>) in
                        // Blocking reads, so off the cooperative pool.
                        Thread.detachNewThread { done.resume(returning: self.ask(server)) }
                    }
                    return (server.name, answer)
                }
            }
            var answers: [String: MCPAnswer] = [:]
            for await (name, answer) in group {
                answers[name] = answer
                each(name, answer)
            }
            return answers
        }
    }

    /// One server, start to stop. Its process ends with the check.
    func ask(_ server: MCPServerDefinition) -> MCPAnswer {
        // A server that is gone before rv's question reaches it is an
        // answer, not the end of this process.
        signal(SIGPIPE, SIG_IGN)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["mcp", "serve", "--server", server.name]
        let (input, output, errors) = (Pipe(), Pipe(), Pipe())
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let said = Mutex<[String]>([])
        do { try process.run() } catch { return .silent("rv could not start itself") }
        let quiet = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            Self.lines(errors.fileHandleForReading.fileDescriptor, until: .distantFuture) { line in
                said.withLock { $0.append(String(decoding: line.prefix(600), as: UTF8.self)) }
                return true
            }
            quiet.signal()
        }
        var total: Int?
        var refusal: String?
        for request in Self.requests {
            Self.send(request, to: input.fileHandleForWriting.fileDescriptor)
        }
        Self.lines(output.fileHandleForReading.fileDescriptor, until: Date().addingTimeInterval(timeout)) { line in
            guard let message = try? JSONValue.parse(Data(line)) else { return true }
            if let error = message["error"]?["message"]?.stringValue, message["id"]?.intValue != 3 { refusal = refusal ?? error }
            if message["id"]?.intValue == 2, let listed = message["result"]?["tools"]?.arrayValue {
                // Search mode lists rv's two tools whatever the server has.
                guard listed.contains(where: { $0["name"]?.stringValue == MCPGatewayCore.searchToolName }) == false else { return true }
                total = listed.count
                return false
            }
            if message["id"]?.intValue == 3 {
                total = message["result"]?["structuredContent"]?["total"]?.intValue
                return total == nil
            }
            return refusal == nil
        }
        // Its input closed is how an app stops it; then no wait past 2 s.
        try? input.fileHandleForWriting.close()
        let stopBy = Date().addingTimeInterval(2)
        while process.isRunning, Date() < stopBy { usleep(20_000) }
        if process.isRunning { process.terminate() }
        _ = quiet.wait(timeout: .now() + 1)
        return Self.answer(server, tools: total, refusal: refusal, said: said.withLock { $0 })
    }

    static let requests: [JSONValue] = [
        .object([
            "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("initialize"),
            "params": .object([
                "protocolVersion": .string("2025-06-18"), "capabilities": .object([:]),
                "clientInfo": .object(["name": .string("rv check"), "version": .string("1")]),
            ]),
        ]),
        .object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]),
        .object(["jsonrpc": .string("2.0"), "id": .int(2), "method": .string("tools/list")]),
        .object([
            "jsonrpc": .string("2.0"), "id": .int(3), "method": .string("tools/call"),
            "params": .object([
                "name": .string(MCPGatewayCore.searchToolName),
                "arguments": .object(["query": .string(""), "limit": .int(50)]),
            ]),
        ]),
    ]

    /// `said`: serve's own lines and the server's, oldest first. A server
    /// with no tools answered only when nothing said it failed.
    static func answer(_ server: MCPServerDefinition, tools: Int?, refusal: String?, said: [String]) -> MCPAnswer {
        if let tools, tools > 0 { return .answers(tools: tools) }
        let own = said.compactMap { line in line.hasPrefix("[rv mcp] ") ? String(line.dropFirst(9)) : nil }
        let failed = own.last { line in
            ["could not start", "not starting", "failed to initialize", "did not answer", "exited", " is off", "could not reach"]
                .contains { line.contains($0) }
        }
        if tools != nil, failed == nil, refusal == nil { return .answers(tools: 0) }
        let all = said.joined(separator: "\n").lowercased()
        if PathText.lastComponent(server.command) == "docker" { return .needsDocker }
        if server.remote != nil, ["401", "unauthorized", "invalid_token", "sign in", "oauth"].contains(where: all.contains) {
            return .needsSignIn
        }
        let why = (failed ?? refusal ?? "it said nothing back").split(separator: "\n").first.map(String.init) ?? ""
        return .silent(MCPDisplayedText.field(why))
    }

    private static func send(_ message: JSONValue, to fd: Int32) {
        let bytes = Array((message.compactText + "\n").utf8)
        var sent = 0
        while sent < bytes.count {
            let rest = Array(bytes[sent...])
            let n = write(fd, rest, rest.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return }
            sent += n
        }
    }

    /// Whole lines from `fd`, until `each` returns false, the other end
    /// closes, or `deadline`.
    private static func lines(_ fd: Int32, until deadline: Date, _ each: ([UInt8]) -> Bool) {
        var pending: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return }
            var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&waiting, 1, Int32(min(left, 5) * 1000) + 1)
            if ready < 0, errno == EINTR { continue }
            guard ready >= 0 else { return }
            if ready == 0 { continue }
            let n = read(fd, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return }
            pending += buffer[0..<n]
            while let end = pending.firstIndex(of: 0x0A) {
                let line = Array(pending[..<end])
                pending.removeSubrange(...end)
                guard each(line) else { return }
            }
            // One answer can be large; one with no end is not an answer.
            guard pending.count < 32 * 1024 * 1024 else { return }
        }
    }
}
