import Darwin
import Foundation
import RVMicroVMCore
import Synchronization

/// Dev servers in the box, opened on the Mac (``BoxPortWatch``): once a
/// second the holder asks the guest relay's `fwd=` socket which ports are
/// listening, asks the owner once per new port (a dialog, since the agent
/// owns the terminal), remembers the answer in `vm.json`, and binds the
/// Mac's 127.0.0.1:<port> for a yes. Each accepted connection opens a new
/// `fwd=` connection whose first line names the port.
///
/// Fail closed: a dialog that fails, times out or prints anything but yes
/// or no opens nothing and records nothing; a `list` that fails or is cut
/// is read as what arrived (a port seen nowhere is never opened).
final class BoxPortForwarder: Sendable {
    private struct State {
        var watch: BoxPortWatch
        var grants: BoxPortGrants
        var listeners: [Int: Int32] = [:]
        var note: (@Sendable (String) -> Void)?
    }

    private let hostSocket: String
    private let projectName: String
    private let layout: BoxProjectVMLayout
    private let state: Mutex<State>
    private let stopped = Atomic<Bool>(false)
    private let budget = BridgeBudget()

    private init(hostSocket: String, projectName: String, layout: BoxProjectVMLayout, reserved: Set<Int>, grants: BoxPortGrants) {
        self.hostSocket = hostSocket
        self.projectName = projectName
        self.layout = layout
        self.state = Mutex(State(watch: BoxPortWatch(reserved: reserved), grants: grants))
    }

    /// `reserved`: rv's relayed ports and the ports published at boot.
    static func start(
        hostSocket: String, project: String, layout: BoxProjectVMLayout, reserved: Set<Int>
    ) -> BoxPortForwarder {
        let forwarder = BoxPortForwarder(
            hostSocket: hostSocket, projectName: (project as NSString).lastPathComponent, layout: layout,
            reserved: reserved, grants: BoxVMRecordFile.read(layout).forwardGrants)
        Thread.detachNewThread { [forwarder] in forwarder.pollLoop() }
        return forwarder
    }

    /// Where the one-line notes go (the attached sessions).
    func onNote(_ note: @escaping @Sendable (String) -> Void) {
        state.withLock { $0.note = note }
    }

    /// A relay lane opened on `ports` (``BoxPortWatch/reserveLane(_:)``).
    func reserveLane(_ ports: [Int]) {
        let actions = state.withLock { $0.watch.reserveLane(ports) }
        perform(actions)
    }

    /// The lane on `ports` closed.
    func releaseLane(_ ports: [Int]) {
        state.withLock { $0.watch.releaseLane(ports) }
    }

    func stop() {
        guard stopped.exchange(true, ordering: .acquiringAndReleasing) == false else { return }
        // Each accept loop sees its port gone and closes its listener.
        state.withLock { $0.listeners = [:] }
    }

    // MARK: The poll

    private func pollLoop() {
        while stopped.load(ordering: .acquiring) == false {
            if let text = list() {
                let ports = BoxGuestListeners.ports(procNet: text)
                let actions = state.withLock { state in state.watch.observe(ports, grants: state.grants) }
                perform(actions)
            }
            Thread.sleep(forTimeInterval: 1)
        }
    }

    /// The guest's `/proc/net/tcp*` text, nil when the relay did not answer.
    private func list() -> String? {
        guard let fd = connectUnix(path: hostSocket) else { return nil }
        defer { close(fd) }
        SocketBridge.suppressSigpipe(fd)
        // A paused VM accepts and never answers: give up after 2 s.
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard writeAll(fd, Array(BoxPortForwardWire.listRequest.utf8)) else { return nil }
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while bytes.count < BoxPortForwardWire.maxListBytes {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            if count < 0 { return nil }
            if count == 0 { break }
            bytes += buffer[0..<count]
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func perform(_ actions: [BoxPortWatch.Action]) {
        for action in actions {
            switch action {
            case .ask(let port):
                Thread.detachNewThread { [self] in ask(port) }
            case .open(let port, let browse):
                open(port, browse: browse)
            case .close(let port):
                _ = state.withLock { $0.listeners.removeValue(forKey: port) }
            case .note(let line):
                note(line)
            }
        }
    }

    private func note(_ line: String) {
        state.withLock { $0.note }?(line)
    }

    // MARK: The question

    private func ask(_ port: Int) {
        let yes = Self.dialog(projectName: projectName, port: port)
        if let yes {
            var record = BoxVMRecordFile.read(layout)
            record.recordForward(port, yes: yes)
            BoxVMRecordFile.write(record, layout)
        }
        let actions = state.withLock { state -> [BoxPortWatch.Action] in
            if let yes { state.grants.record(port, yes: yes) }
            return state.watch.answered(port, yes: yes)
        }
        guard stopped.load(ordering: .acquiring) == false else { return }
        perform(actions)
    }

    /// The owner's answer, nil when there was none.
    private static func dialog(projectName: String, port: Int) -> Bool? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = BoxPortForward.askArguments(projectName: projectName, port: port)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return BoxPortForward.answer(
            osascriptOutput: String(decoding: data.prefix(64), as: UTF8.self), exitStatus: process.terminationStatus)
    }

    // MARK: The Mac side

    private func open(_ port: Int, browse: Bool) {
        guard stopped.load(ordering: .acquiring) == false else { return }
        guard let fd = PublishRelay.bindLoopback(port: port) else {
            perform(state.withLock { $0.watch.openFailed(port) })
            return
        }
        state.withLock { $0.listeners[port] = fd }
        Thread.detachNewThread { [self] in acceptLoop(port: port, listener: fd) }
        // The line lands in the agent's screen. An ephemeral listener (an
        // agent's own server, a sign-in callback) is nothing to visit, so
        // it opens quietly.
        if BoxPortForward.isEphemeral(port) == false { note(BoxPortForward.openedLine(port: port)) }
        if browse {
            let browser = Process()
            browser.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            browser.arguments = [BoxPortForward.url(port: port)]
            try? browser.run()
        }
    }

    private func isCurrent(port: Int, listener: Int32) -> Bool {
        stopped.load(ordering: .acquiring) == false && state.withLock { $0.listeners[port] == listener }
    }

    private func acceptLoop(port: Int, listener: Int32) {
        defer { close(listener) }
        guard let request = BoxPortForwardWire.connectRequest(port: port) else { return }
        while isCurrent(port: port, listener: listener) {
            var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            if poll(&descriptor, 1, 250) <= 0 { continue }
            let client = accept(listener, nil, nil)
            if client < 0 { continue }
            SocketBridge.suppressSigpipe(client)
            guard budget.tryAcquire() else {
                close(client)
                continue
            }
            Thread.detachNewThread { [budget, hostSocket] in
                if let upstream = connectUnix(path: hostSocket) {
                    SocketBridge.suppressSigpipe(upstream)
                    if writeAll(upstream, Array(request.utf8)) {
                        SocketBridge.bridge(client: client, upstream: upstream)
                    } else {
                        close(upstream)
                        close(client)
                    }
                } else {
                    close(client)
                }
                budget.release()
            }
        }
    }
}
