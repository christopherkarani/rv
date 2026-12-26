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

/// A box VM made of nothing: it records what the holder asks of it, in
/// order, and lets a test decide how an agent ends.
final class FakeMachine: BoxGuestMachine {
    let plan: BoxVMBootPlan
    let project: String
    let imageEnvironment = ["PATH=/usr/bin", "HOME=/home/rv"]
    let busyPublishPorts: [Int] = []
    let ports: BoxPortForwarder

    private struct State {
        var events: [String] = []
        var agents: [String: FakeProcess] = [:]
        var browser: BoxBrowserGuest?
    }

    private let state = Mutex(State())

    init(options: BoxHoldOptions, request: BoxAttachRequest) throws {
        project = options.project
        let box = try #require(try BoxRunRequest.validate(
            project: options.project, id: options.id.rawValue, agent: request.agent,
            publishPorts: request.publishPorts).get())
        plan = try BoxVMBoot.plan(
            request: box, layout: options.boxLayout, home: "/home/rv", user: "rv", seeded: true, treeBytes: 0,
            servicePorts: request.relayPorts, grants: BoxPortGrants()).get()
        // Nothing listens there: the forwarder finds no ports and asks nothing.
        ports = BoxPortForwarder.start(
            hostSocket: "\(options.layout.root.path)/no-such.sock", project: project, layout: options.boxLayout,
            reserved: [])
    }

    var events: [String] { state.withLock { $0.events } }
    var browser: BoxBrowserGuest? { state.withLock { $0.browser } }

    /// Starts the browser service as the Mac's machine does at boot; it is
    /// the process `rv-box-browser`, ready at once.
    func startBrowser(store: BoxBrowserLoginStore, for request: BoxAttachRequest) async {
        let guest = await BoxBrowserGuest.start(store: store, for: request, activity: nil) { request in
            let process = FakeProcess(request, machine: self)
            state.withLock { $0.agents[request.name] = process }
            process.prints("{\"ready\":true}\n")
            return process
        }
        state.withLock { $0.browser = guest }
    }

    func record(_ event: String) { state.withLock { $0.events.append(event) } }

    /// The running agent whose process name starts with `name`.
    func agent(_ name: String) -> FakeProcess? { state.withLock { $0.agents[name] } }

    func command(_ request: BoxGuestCommand) async throws -> any BoxGuestProcess {
        let process = FakeProcess(request, machine: self)
        switch request.name {
        case "rv-export", "rv-seat", "rv-turns", "rv-home", "rv-repair":
            // The start checkpoint and the steps reader run beside the
            // agent, in no fixed order.
            if request.name != "rv-turns" { record(request.name) }
            process.endsAtOnce(printing: request.name == "rv-export" ? "the tree" : "")
        default:
            state.withLock { $0.agents[request.name] = process }
        }
        return process
    }

    func setRelays(openPorts ports: Set<Int>, lanesOpen: Bool) {
        record("relays \(ports.sorted()) lanes \(lanesOpen ? "open" : "shut")")
    }

    func openLane(_ lane: Int, ports: [Int]) async -> BoxOpenLane? {
        record("open lane \(lane) \(ports)")
        var targets = BoxLaneTargets()
        return BoxOpenLane(
            lease: targets.open(lane: lane, ports: ports),
            relay: FakeProcess(BoxGuestCommand(name: "rv-lane-\(lane)", arguments: []), machine: self))
    }

    func closeLane(_ lane: BoxOpenLane) async { record("close lane \(lane.lease.lane)") }
    func stageHome(token: String, home: String?) async -> Bool { true }
    func usage() async -> BoxGuestUsage? { nil }
    func rest() async throws { record("rest") }
    func wake() async throws { record("wake") }

    func stop() async {
        ports.stop()
        record("stop")
    }
}

final class FakeProcess: BoxGuestProcess {
    let request: BoxGuestCommand
    private let machine: FakeMachine
    private let ended = OneShotStatus()
    private let sizes = Mutex<[String]>([])

    init(_ request: BoxGuestCommand, machine: FakeMachine) {
        self.request = request
        self.machine = machine
    }

    var resizes: [String] { sizes.withLock { $0 } }

    func endsAtOnce(printing text: String) {
        if text.isEmpty == false { try? request.output?.write(Data(text.utf8)) }
        ended.signal(0)
    }

    func prints(_ text: String) { try? request.output?.write(Data(text.utf8)) }
    func exits(_ status: Int32) { ended.signal(status) }

    func start() async throws {}
    func wait() async throws -> Int32 { await ended.wait() }

    /// As a program with no handler of its own.
    func signal(_ number: Int32) async throws {
        machine.record("\(request.name) signal \(number)")
        ended.signal(128 + number)
    }

    func resize(columns: UInt16, rows: UInt16) async throws { sizes.withLock { $0.append("\(columns)x\(rows)") } }
    func close() async {}
}

/// A holder over fake machines, in a state folder of its own.
final class FakeHost: Sendable {
    let root: String
    let options: BoxHoldOptions
    let holder: BoxHolder
    let done = OneShot()
    private let machines: FakeMachines

    /// `browser`: the box has the browser add-on.
    init(browser: Bool = false) throws {
        signal(SIGPIPE, SIG_IGN)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-holder-\(UUID().uuidString)").path
        let id = try #require(BoxProjectID(String(repeating: "ab", count: 16)))
        options = BoxHoldOptions(
            layout: MicroVMLayout(root: URL(fileURLWithPath: root, isDirectory: true)), image: "img", project: "/work/app",
            id: id, cpus: 1, memoryMiB: 512)
        try FileManager.default.createDirectory(
            atPath: options.boxLayout.directory, withIntermediateDirectories: true)
        let machines = FakeMachines()
        holder = BoxHolder(options: options, done: done) { options, request, _, _ in
            let machine = try machines.boot(options, request)
            if browser {
                await machine.startBrowser(
                    store: BoxBrowserLoginStore(stateRoot: options.layout.root.path, project: options.id),
                    for: request)
            }
            return machine
        }
        self.machines = machines
        holder.activity.onWake { [holder] in Task { await holder.wake() } }
    }

    var boots: [FakeMachine] { machines.all }

    func machine(_ index: Int = 0) throws -> FakeMachine {
        try #require(boots.indices.contains(index) ? boots[index] : nil)
    }

    func request(_ agent: String, relayPorts: [Int] = [41000], terminal: Bool = true) -> BoxAttachRequest {
        BoxAttachRequest(
            project: options.project, image: options.image, agent: agent, command: ["/usr/local/bin/\(agent)"],
            environment: ["TOKEN=stand-in"], terminal: terminal, relayPorts: relayPorts, publishPorts: [])
    }

    func attach() throws -> FakeRun { try FakeRun(holder: holder) }

    deinit { try? FileManager.default.removeItem(atPath: root) }
}

final class FakeMachines: Sendable {
    private let booted = Mutex<[FakeMachine]>([])
    var all: [FakeMachine] { booted.withLock { $0 } }

    func boot(_ options: BoxHoldOptions, _ request: BoxAttachRequest) throws -> FakeMachine {
        let machine = try FakeMachine(options: options, request: request)
        booted.withLock { $0.append(machine) }
        return machine
    }
}

struct TimedOut: Error, CustomStringConvertible {
    let description: String
}

/// `rv-microvm run`'s end of the holder's socket.
final class FakeRun: Sendable {
    private let fd: Int32
    private let seen = Mutex<(frames: [BoxAttachFrame], ended: Bool)>(([], false))

    init(holder: BoxHolder) throws {
        var ends: [Int32] = [-1, -1]
        #if canImport(Darwin)
        let type = SOCK_STREAM
        #else
        let type = Int32(SOCK_STREAM.rawValue)
        #endif
        try #require(socketpair(AF_UNIX, type, 0, &ends) == 0)
        fd = ends[0]
        let connection = BoxConnection(fd: ends[1])
        Thread.detachNewThread { connection.readLoop(holder: holder) }
        Thread.detachNewThread { [self] in read() }
    }

    private func read() {
        var decoder = BoxAttachFrame.Decoder()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { break }
            decoder.feed(Array(buffer[0..<count]))
            while case .success(let frame?) = decoder.next() { seen.withLock { $0.frames.append(frame) } }
        }
        seen.withLock { $0.ended = true }
        HostSocket.close(fd)
    }

    func send(_ frame: BoxAttachFrame) { _ = writeAll(fd, frame.encoded) }

    func ask(_ request: BoxAttachRequest) throws { send(.request(Array(try JSONEncoder().encode(request)))) }

    /// Starts an agent as `rv-microvm run` does: its handshake, then proceed.
    func start(_ request: BoxAttachRequest) async throws {
        try ask(request)
        try await expect(.started)
        send(.proceed)
    }

    /// The process is gone: the holder reads the end of its socket.
    func vanish() { HostSocket.shutDown(fd) }

    var frames: [BoxAttachFrame] { seen.withLock { $0.frames } }

    var output: String {
        String(decoding: frames.flatMap { frame -> [UInt8] in if case .stdout(let bytes) = frame { bytes } else { [] } }, as: UTF8.self)
    }

    var refusal: String? {
        for case .refused(let bytes) in frames { return String(decoding: bytes, as: UTF8.self) }
        return nil
    }

    func expect(_ frame: BoxAttachFrame) async throws {
        try await eventually("\(frame), saw \(frames)") { self.frames.contains(frame) }
    }
}

/// Waits until `condition` holds; throws after ten seconds.
func eventually(_ what: @autoclosure () -> String, _ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while try await condition() == false {
        guard ContinuousClock.now < deadline else { throw TimedOut(description: "never saw \(what())") }
        try await Task.sleep(for: .milliseconds(5))
    }
}
