#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import Testing
@testable import RVBoxHost
@testable import RVMicroVMCore

/// Downloads from a loopback server that answers as each test tells it.
/// One at a time: looking for a free port asks each port in turn, which
/// would use up another test's answer.
@Suite("Resumable download", .serialized, .timeLimit(.minutes(1)))
struct ResumableDownloadTests {
    /// One answer per connection, in order.
    private enum Answer {
        /// The rest of the file from the asked byte, cut after `bytes`.
        case rest(bytes: Int)
        /// The whole file, whatever was asked.
        case whole
        case status(Int)
    }

    private static let file = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

    private final class Server: Sendable {
        let port: Int
        /// The first byte each request asked for; -1 for no range.
        let asked = Mutex<[Int]>([])
        private let stop = ListenerStop()
        /// Where the download puts what arrives.
        private let partial: URL

        init(_ answers: [Answer], partial: URL) throws {
            self.partial = partial
            var found: (port: Int, listener: Int32)?
            for port in 47_400..<47_500 where found == nil {
                found = PublishRelay.bindLoopback(port: port).map { (port, $0) }
            }
            let (port, listener) = try #require(found)
            self.port = port
            Thread.detachNewThread { [self] in
                for answer in answers {
                    guard stop.waitForConnection(listener) else { break }
                    let client = accept(listener, nil, nil)
                    reply(client, answer)
                    HostSocket.close(client)
                }
                HostSocket.close(listener)
            }
        }

        private func reply(_ client: Int32, _ answer: Answer) {
            var request = [UInt8]()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while String(decoding: request, as: UTF8.self).contains("\r\n\r\n") == false {
                let count = readSome(client, &buffer)
                guard count > 0 else { return }
                request += buffer[0..<count]
            }
            let range = String(decoding: request, as: UTF8.self).split(separator: "\r\n")
                .first { $0.lowercased().hasPrefix("range: bytes=") }
                .flatMap { Int($0.dropFirst("range: bytes=".count).dropLast()) }
            asked.withLock { $0.append(range ?? -1) }
            let start = range ?? 0
            let file = ResumableDownloadTests.file
            switch answer {
            case .rest(let bytes):
                let status = range == nil
                    ? "200 OK" : "206 Partial Content\r\nContent-Range: bytes \(start)-\(file.count - 1)/\(file.count)"
                send(client, status, length: file.count - start, file[start..<min(file.count, start + bytes)])
                if start + bytes < file.count { waitUntilReceived(start + bytes) }
            case .whole:
                send(client, "200 OK", length: file.count, file)
            case .status(let code):
                send(client, "\(code) No", length: 0, Data())
            }
        }

        /// URLSession on a Mac may throw away bytes it has not handed over
        /// yet when the connection drops, so a drop comes after they are in
        /// the file.
        private func waitUntilReceived(_ size: Int) {
            for _ in 0..<1_000 where fileSize(partial) < size { usleep(5_000) }
        }

        private func send(_ client: Int32, _ status: String, length: Int, _ body: Data) {
            let head = "HTTP/1.1 \(status)\r\nContent-Length: \(length)\r\nConnection: close\r\n\r\n"
            _ = writeAll(client, Array(head.utf8) + Array(body))
        }
    }

    private func fetch(_ answers: [Answer], have: Data = Data()) async throws -> (result: Data, asked: [Int]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-download-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let partial = root.appendingPathComponent("file.partial")
        try have.write(to: partial)
        let server = try Server(answers, partial: partial)
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/file"))
        let reporter = PrepareReporter(layout: MicroVMLayout(root: root), environment: [:])
        _ = try await ResumableDownload(reporter: reporter)
            .fetch(url, into: partial, expectedSize: Int64(Self.file.count))
        return (try Data(contentsOf: partial), server.asked.withLock { $0 })
    }

    @Test func aDroppedDownloadGoesOnFromWhereItStopped() async throws {
        let (result, asked) = try await fetch([.rest(bytes: 100_000), .rest(bytes: 300_000)])
        #expect(result == Self.file)
        #expect(asked == [-1, 100_000])
    }

    @Test func whatIsHereAlreadyIsNotAskedForAgain() async throws {
        let (result, asked) = try await fetch([.rest(bytes: 300_000)], have: Self.file.prefix(250_000))
        #expect(result == Self.file)
        #expect(asked == [250_000])
    }

    @Test func aServerThatSendsTheWholeFileReplacesWhatIsHere() async throws {
        let (result, _) = try await fetch([.whole], have: Data(repeating: 0, count: 1_000))
        #expect(result == Self.file)
    }

    @Test func aMissingFileIsNotTriedAgain() async throws {
        await #expect(throws: DownloadFailure.self) { try await fetch([.status(404)]) }
    }

    /// A download that ended used to take the process down now and then.
    @Test func manyInARowAllArrive() async throws {
        for _ in 0..<60 {
            let (result, _) = try await fetch([.rest(bytes: 300_000)])
            #expect(result == Self.file)
        }
    }

    @Test(arguments: [0, 1, 20])
    func aCancelledDownloadEnds(afterMilliseconds: Int) async throws {
        let download = Task { try await fetch([]) }
        try await Task.sleep(for: .milliseconds(afterMilliseconds))
        download.cancel()
        await #expect { try await download.value } throws: { error in
            error is CancellationError || error is URLError || error is DownloadFailure
        }
    }

    // MARK: The answers of one request

    /// What a file that held "here " holds after `answers` and then `parts`,
    /// and which parts started it over.
    private func body(answers: [Int], parts: [String]) throws -> (text: String, restarts: [Bool]) {
        let partial = FileManager.default.temporaryDirectory.appendingPathComponent("rv-body-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: partial) }
        try Data("here ".utf8).write(to: partial)
        var body = try RangeTransfer.Body(partial)
        defer { body.close() }
        for answer in answers { try body.answered(answer) }
        let restarts = try parts.map { try body.write(Data($0.utf8)) }
        return (try String(contentsOf: partial, encoding: .utf8), restarts)
    }

    /// URLSession on Linux reports the 200 with which an HTTPS proxy opens
    /// its tunnel, before the server's own answer.
    @Test func aProxysOwnAnswerThrowsNothingAway() throws {
        let (text, restarts) = try body(answers: [200, 206], parts: ["and ", "there"])
        #expect(text == "here and there")
        #expect(restarts == [false, false])
    }

    @Test func theWholeFileStartsOver() throws {
        let (text, restarts) = try body(answers: [200], parts: ["all ", "of it"])
        #expect(text == "all of it")
        #expect(restarts == [true, false])
    }

    @Test func anErrorAfterTheProxysAnswerIsAnError() {
        #expect(throws: RangeTransfer.Status.self) { try body(answers: [200, 404], parts: []) }
    }
}
