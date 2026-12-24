import Darwin
import Foundation
import RVMicroVMCore
import Synchronization

/// Dev servers in the box, opened on the Mac (``BoxPortWatch``): the
/// holder asks the guest relay's `fwd=` socket which ports are listening
/// (every second while the box is busy, every ``quietPollSeconds`` once
/// it has been quiet a while, and not at all while it rests), asks the owner once per new port (a dialog, since the agent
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
        var listeners: [Int: (fd: Int32, stop: ListenerStop)] = [:]
        var note: (@Sendable (String) -> Void)?
        var changed: (@Sendable () -> Void)?
    }

    /// Busy: something happened in the box this recently.
    static let busySeconds: Double = 60
    /// How often a quiet box is asked (a dev server a background job
    /// starts shows up within this).
    static let quietPollSeconds: Double = 10

    private let hostSocket: String
    private let projectName: String
    private let layout: BoxProjectVMLayout
    private let state: Mutex<State>
    private let stopped = Atomic<Bool>(false)
    private let budget = BridgeBudget()
    private let activity: BoxActivity?
    /// Set while the VM rests: a paused guest answers nothing.
    private let resting = Atomic<Bool>(false)
    /// Ends the poll's sleep early: on stop, and on waking from a rest.
    private let nudge = DispatchSemaphore(value: 0)

    private init(
        hostSocket: String, projectName: String, layout: BoxProjectVMLayout, reserved: Set<Int>,
        grants: BoxPortGrants, activity: BoxActivity?
    ) {
        self.hostSocket = hostSocket
        self.projectName = projectName
        self.layout = layout
        self.activity = activity
        self.state = Mutex(State(watch: BoxPortWatch(reserved: reserved), grants: grants))
    }

    /// `reserved`: rv's relayed ports and the ports published at boot.
    static func start(
        hostSocket: String, project: String, layout: BoxProjectVMLayout, reserved: Set<Int>,
        activity: BoxActivity? = nil
    ) -> BoxPortForwarder {
        let forwarder = BoxPortForwarder(
            hostSocket: hostSocket, projectName: (project as NSString).lastPathComponent, layout: layout,
            reserved: reserved, grants: BoxVMRecordFile.read(layout).forwardGrants, activity: activity)
        Thread.detachNewThread { [forwarder] in forwarder.pollLoop() }
        return forwarder
    }

    /// Where the one-line notes go (the attached sessions).
    func onNote(_ note: @escaping @Sendable (String) -> Void) {
        state.withLock { $0.note = note }
    }

    /// Called after a port opens or closes on the Mac (the roster names them).
    func onChange(_ changed: @escaping @Sendable () -> Void) {
        state.withLock { $0.changed = changed }
    }

    /// The box ports open on this Mac now that are worth visiting: an
    /// ephemeral listener (a sign-in callback) is not named.
    var openPorts: [Int] {
        state.withLock { Array($0.listeners.keys) }.filter { BoxPortForward.isEphemeral($0) == false }.sorted()
    }

    /// The agent printed a sign-in link whose callback is box port `port`:
    /// it opens on this Mac with no question (Chris, 23 Dec 2026).
    func signInLink(_ port: Int) {
        guard stopped.load(ordering: .acquiring) == false else { return }
        perform(state.withLock { $0.watch.signInLink(port) })
        nudge.signal()
    }

    private func changed() {
        state.withLock { $0.changed }?()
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
        // Each accept loop's stop fires; it closes its listener.
        let listeners = state.withLock { state -> [(fd: Int32, stop: ListenerStop)] in
            defer { state.listeners = [:] }
            return Array(state.listeners.values)
        }
        listeners.forEach { $0.stop.fire() }
        nudge.signal()
    }

    /// The VM is about to pause: ask the guest nothing until ``wake()``.
    func rest() { resting.store(true, ordering: .releasing) }

    /// The VM runs again: ask at once, then on the usual beat.
    func wake() {
        resting.store(false, ordering: .releasing)
        nudge.signal()
    }

    // MARK: The poll

    private func pollLoop() {
        while stopped.load(ordering: .acquiring) == false {
            if resting.load(ordering: .acquiring) == false, let text = list() {
                let ports = BoxGuestListeners.ports(procNet: text)
                let actions = state.withLock { state in state.watch.observe(ports, grants: state.grants) }
                perform(actions)
            }
            _ = nudge.wait(timeout: .now() + nextPollSeconds())
        }
    }

    /// One second while the box is busy (an agent's new dev server opens
    /// at once); longer once it has been quiet; a day while it rests (its
    /// wake nudges the loop).
    private func nextPollSeconds() -> Double {
        if resting.load(ordering: .acquiring) { return 86_400 }
        guard let activity else { return 1 }
        return activity.now - activity.last < Self.busySeconds ? 1 : Self.quietPollSeconds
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
                state.withLock { $0.listeners.removeValue(forKey: port) }?.stop.fire()
                changed()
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

    /// The owner's answer, nil when there was none. rv's own app asks; when
    /// it is missing or fails, `osascript` asks the same thing.
    private static func dialog(projectName: String, port: Int) -> Bool? {
        let question = BoxPortForward.question(projectName: projectName, port: port)
        let answer = run(MacNotice.ask(question, home: NSHomeDirectory())) ?? run(MacNotice.fallbackAsk(question))
        switch answer {
        case .yes: return true
        case .no: return false
        case .unanswered, nil: return nil
        }
    }

    private static func run(_ command: MacNotice.Command) -> MacNotice.Answer? {
        let process = MacNotice.process(command)
        let output = Pipe()
        process.standardOutput = output
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return MacNotice.answer(
            output: String(decoding: data.prefix(64), as: UTF8.self), exitStatus: process.terminationStatus)
    }

    // MARK: The Mac side

    private func open(_ port: Int, browse: Bool) {
        guard stopped.load(ordering: .acquiring) == false else { return }
        guard let fd = PublishRelay.bindLoopback(port: port) else {
            perform(state.withLock { $0.watch.openFailed(port) })
            return
        }
        let stop = ListenerStop()
        state.withLock { $0.listeners[port] = (fd, stop) }
        Thread.detachNewThread { [self] in acceptLoop(port: port, listener: fd, stop: stop) }
        changed()
        // A session still starting shows the line; a running agent's screen
        // never does (`rv box list` names the port). An ephemeral listener
        // (an agent's own server, a sign-in callback) is nothing to visit,
        // so it opens quietly.
        if BoxPortForward.isEphemeral(port) == false { note(BoxPortForward.openedLine(port: port)) }
        if browse {
            let browser = Process()
            browser.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            browser.arguments = [BoxPortForward.url(port: port)]
            try? browser.run()
        }
    }

    private func isCurrent(port: Int, listener: Int32) -> Bool {
        stopped.load(ordering: .acquiring) == false && state.withLock { $0.listeners[port]?.fd == listener }
    }

    private func acceptLoop(port: Int, listener: Int32, stop: ListenerStop) {
        defer { close(listener) }
        guard let request = BoxPortForwardWire.connectRequest(port: port) else { return }
        while isCurrent(port: port, listener: listener), stop.waitForConnection(listener) {
            let client = accept(listener, nil, nil)
            if client < 0 { continue }
            SocketBridge.suppressSigpipe(client)
            // Wakes a resting box before the bridge reaches into it.
            activity?.touch()
            guard budget.tryAcquire() else {
                close(client)
                continue
            }
            Thread.detachNewThread { [budget, hostSocket, activity] in
                if let upstream = connectUnix(path: hostSocket) {
                    SocketBridge.suppressSigpipe(upstream)
                    if writeAll(upstream, Array(request.utf8)) {
                        SocketBridge.bridge(client: client, upstream: upstream, activity: activity)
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
