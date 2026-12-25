import Foundation
import Glibc
import Synchronization
import Testing
@testable import RVBoxHost
@testable import RVFirecracker

/// One command over the wire, against a guest the test plays.
@Suite("Guest process", .timeLimit(.minutes(1)))
struct GuestProcessTests {
    private final class Log: Sendable {
        let lines = Mutex<[String]>([])
        func add(_ line: String) { lines.withLock { $0.append(line) } }
        var all: [String] { lines.withLock { $0 } }
    }

    private let echo = GuestRequest(arguments: ["/bin/echo", "hi there"], environment: ["A=1"], directory: "/work", user: "rv")

    private func process(
        _ guest: FakeGuest, _ request: GuestRequest? = nil, input: AsyncStream<Data>? = nil,
        output: CapturedOutput? = nil, errors: CapturedOutput? = nil
    ) async throws -> FirecrackerGuestProcess {
        try await FirecrackerGuestProcess(request ?? echo, over: guest.channel, input: input, output: output, errors: errors)
    }

    @Test func aCommandIsAskedForRunsAndEnds() async throws {
        let asked = Log()
        let guest = try FakeGuest { peer in
            peer.request().forEach(asked.add)
            peer.send("R")
            peer.send("O", "out")
            peer.send("X", "err")
            peer.send("Q", [7])
        }
        let (output, errors) = (CapturedOutput(), CapturedOutput())
        let command = try await process(guest, output: output, errors: errors)
        try await command.start()
        #expect(try await command.wait() == 7)
        #expect(output.text == "out" && errors.text == "err")
        #expect(asked.all == ["A /bin/echo", "A hi there", "E A=1", "D /work", "U rv"])
    }

    @Test func aCommandThatCannotRunFailsToStartWithTheReason() async throws {
        let guest = try FakeGuest { peer in
            _ = peer.request()
            peer.send("X", "cannot run /no/such\n")
            peer.send("Q", [127])
        }
        let command = try await process(guest)
        await #expect(throws: GuestChannelError.refused("cannot run /no/such")) { try await command.start() }
        let refusing = try FakeGuest { peer in
            _ = peer.request()
            peer.send("F", "no such user in the image")
        }
        let other = try await process(refusing)
        await #expect(throws: GuestChannelError.refused("no such user in the image")) { try await other.start() }
    }

    @Test func aConnectionThatEndsEarlyIsNeverASuccess() async throws {
        let guest = try FakeGuest { peer in
            _ = peer.request()
            peer.send("R")
            peer.send("O", "half")
        }
        let command = try await process(guest)
        try await command.start()
        await #expect(throws: GuestChannelError.lost) { try await command.wait() }
    }

    @Test func framesThatMakeNoSenseEndTheCommand() async throws {
        let cases: [([UInt8], GuestChannelError)] = [
            ([0x5a, 0, 0, 0, 0], .unknownFrame(0x5a)),
            ([UInt8(ascii: "O"), 0xff, 0xff, 0xff, 0xff], .frameTooLarge(0xffff_ffff)),
            ([UInt8(ascii: "Q"), 0, 0, 0, 2, 0, 0], .badLength(type: UInt8(ascii: "Q"), length: 2)),
            (GuestWire.frame("R"), .outOfPlace(UInt8(ascii: "R"))),
            (GuestWire.frame("K", [0, 0, 0, 1]), .outOfPlace(UInt8(ascii: "K"))),
            (GuestWire.frame("F", [0x61]), .outOfPlace(UInt8(ascii: "F"))),
        ]
        for (bytes, reason) in cases {
            let guest = try FakeGuest { peer in
                _ = peer.request()
                peer.send("R")
                peer.raw(bytes)
                // A success it adds afterwards counts for nothing.
                peer.send("Q", [0])
                peer.waitForClose()
            }
            let command = try await process(guest)
            try await command.start()
            await #expect(throws: reason) { try await command.wait() }
        }
    }

    @Test func outputBeforeTheCommandRunsIsRefused() async throws {
        let guest = try FakeGuest { peer in
            _ = peer.request()
            peer.send("O", "early")
            peer.waitForClose()
        }
        let output = CapturedOutput()
        let command = try await process(guest, output: output)
        await #expect(throws: GuestChannelError.outOfPlace(UInt8(ascii: "O"))) { try await command.start() }
        #expect(output.text.isEmpty)
    }

    @Test func stdinWaitsForTheCommandAndASignalDoesNot() async throws {
        let taken = Mutex(0)
        let full = OneShot()
        let signalled = OneShot()
        let guest = try FakeGuest { peer in
            _ = peer.request()
            peer.send("R")
            var held = 0
            while let frame = peer.frame() {
                switch frame.type {
                case "I":
                    held += frame.payload.count
                    // Never more than the window without a word from here.
                    if held > GuestWire.stdinWindow { return }
                    if held == GuestWire.stdinWindow { full.signal(true) }
                case "S":
                    guard frame.payload == [15] else { return }
                    taken.withLock { $0 = held }
                    signalled.signal(true)
                    // Now it reads: the rest may come.
                    peer.send("K", GuestWire.bigEndian(UInt32(held)))
                    held = 0
                case "C":
                    taken.withLock { $0 += held }
                    peer.send("Q", [0])
                    return
                default: return
                }
            }
        }
        let total = GuestWire.stdinWindow + 300_000
        let (input, feed) = AsyncStream.makeStream(of: Data.self)
        feed.yield(Data(count: total))
        feed.finish()
        let command = try await process(guest, input: input)
        try await command.start()
        // The window fills; the signal still goes past it.
        #expect(await full.wait())
        try await command.signal(15)
        #expect(await signalled.wait())
        #expect(try await command.wait() == 0)
        #expect(taken.withLock { $0 } == total)
    }

    @Test func aTerminalHasASizeAndNoEndOfInput() async throws {
        let seen = Log()
        let guest = try FakeGuest { peer in
            seen.add(peer.request().last ?? "")
            peer.send("R")
            while let frame = peer.frame() {
                seen.add("\(frame.type) \(frame.payload)")
                if frame.type == "W" { peer.send("Q", [0]) }
            }
        }
        var request = echo
        request.terminal = true
        let (input, feed) = AsyncStream.makeStream(of: Data.self)
        feed.finish()
        let command = try await process(guest, request, input: input)
        try await command.start()
        try await Task.sleep(for: .milliseconds(30))
        try await command.resize(columns: 300, rows: 50)
        #expect(try await command.wait() == 0)
        #expect(seen.all == ["T [0, 24, 0, 80]", "W [0, 50, 1, 44]"])
    }

    @Test func closingHangsTheCommandUp() async throws {
        let closed = OneShot()
        let guest = try FakeGuest { peer in
            _ = peer.request()
            peer.send("R")
            peer.waitForClose()
            closed.signal(true)
        }
        let command = try await process(guest)
        try await command.start()
        await command.close()
        #expect(await closed.wait())
        await #expect(throws: GuestChannelError.lost) { try await command.wait() }
        await #expect(throws: GuestChannelError.self) { try await command.signal(9) }
    }

    @Test func aSlowSinkHoldsTheGuestBack() async throws {
        // Blocks until the test lets go, as a full disk's writer would.
        final class Slow: BoxOutputSink {
            let gate = DispatchSemaphore(value: 0)
            let bytes = Mutex(0)
            func write(_ data: Data) throws {
                gate.wait()
                gate.signal()
                bytes.withLock { $0 += data.count }
            }
            func close() throws {}
        }
        let sent = Mutex(0)
        let total = 16 << 20
        let guest = try FakeGuest { peer in
            _ = peer.request()
            peer.send("R")
            for _ in 0..<(total / 32_768) {
                peer.send("O", [UInt8](repeating: 1, count: 32_768))
                sent.withLock { $0 += 32_768 }
            }
            peer.send("Q", [0])
        }
        let sink = Slow()
        let command = try await FirecrackerGuestProcess(echo, over: guest.channel, output: sink)
        try await command.start()
        try await Task.sleep(for: .milliseconds(200))
        #expect(sent.withLock { $0 } < 4 << 20)
        sink.gate.signal()
        #expect(try await command.wait() == 0)
        #expect(sink.bytes.withLock { $0 } == total)
    }

    @Test func outputThatCannotBeWrittenIsNeverASuccess() async throws {
        struct Broken: BoxOutputSink {
            func write(_ data: Data) throws { throw CocoaError(.fileWriteOutOfSpace) }
            func close() throws {}
        }
        let guest = try FakeGuest { peer in
            _ = peer.request()
            // One write, so its status is already here when the sink fails.
            peer.raw(GuestWire.frame("R") + GuestWire.frame("O", [1]) + GuestWire.frame("Q", [0]))
            peer.waitForClose()
        }
        let command = try await FirecrackerGuestProcess(echo, over: guest.channel, output: Broken())
        try await command.start()
        await #expect(throws: GuestChannelError.outputLost) { try await command.wait() }
    }

    @Test func aVMThatDoesNotAnswerIsAnErrorNotAWait() async throws {
        let nobody = GuestChannel(socketPath: "/tmp/rv-no-such.sock")
        await #expect(throws: GuestChannelError.self) { try await FirecrackerGuestProcess(echo, over: nobody) }
        #expect(await nobody.waitReady(within: .milliseconds(60), isAlive: { true }) == false)
        #expect(await nobody.waitReady(within: .seconds(30), isAlive: { false }) == false)
        let deaf = try FakeGuest(answer: "NO\n") { _ in }
        await #expect(throws: GuestChannelError.notAnswering("no guest program listens")) {
            try await FirecrackerGuestProcess(echo, over: deaf.channel)
        }
        let silent = try FakeGuest(answer: "", patience: 1) { $0.waitForClose() }
        await #expect(throws: GuestChannelError.notAnswering("no guest program listens")) {
            try await FirecrackerGuestProcess(echo, over: silent.channel)
        }
    }

    @Test func poweringOffAsksForExactlyThat() async throws {
        let asked = Log()
        let guest = try FakeGuest { peer in
            while let frame = peer.frame() { asked.add("\(frame.type) \(frame.payload.count)") }
            asked.add("closed")
        }
        #expect(await guest.channel.waitReady(within: .seconds(5), isAlive: { true }))
        try await guest.channel.powerOff()
        for _ in 0..<200 where asked.all.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(asked.all.sorted() == ["P 0", "closed", "closed"])
    }
}
