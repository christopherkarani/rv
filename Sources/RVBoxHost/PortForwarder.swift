#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore
import Synchronization

/// Dev servers in the box, opened on this computer (``BoxPortWatch``): the
/// holder asks the guest relay's `fwd=` socket which ports are listening
/// (every second while the box is busy, every ``quietPollSeconds`` once
/// it has been quiet a while, and not at all while it rests), has the owner
/// asked once per new port (on a Mac in a dialog, since the agent owns the
/// terminal; on Linux ``BoxHolder`` borrows an agent's terminal for it),
/// remembers the answer in `vm.json`, and binds 127.0.0.1:<port> here for a
/// yes. Each accepted connection opens a new `fwd=` connection whose first
/// line names the port.
///
/// Fail closed: a question that fails, times out or gets anything but yes
/// or no opens nothing and records nothing; a `list` that fails or is cut
/// is read as what arrived (a port seen nowhere is never opened).
package final class BoxPortForwarder: Sendable {
    private struct State {
        var watch: BoxPortWatch
        var grants: BoxPortGrants
        var listeners: [Int: (fd: Int32, stop: ListenerStop)] = [:]
        var note: (@Sendable (String) -> Void)?
        var onQuestion: (@Sendable () -> Void)?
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
    private let asksAtTerminal: Bool
    /// Set while the VM rests: a paused guest answers nothing.
    private let resting = Atomic<Bool>(false)
    /// Ends the poll's sleep early: on stop, and on waking from a rest.
    private let nudge = DispatchSemaphore(value: 0)

    private init(
        hostSocket: String, projectName: String, layout: BoxProjectVMLayout, reserved: Set<Int>,
        grants: BoxPortGrants, activity: BoxActivity?, asksAtTerminal: Bool
    ) {
        self.hostSocket = hostSocket
        self.projectName = projectName
        self.layout = layout
        self.activity = activity
        self.asksAtTerminal = asksAtTerminal
        self.state = Mutex(State(watch: BoxPortWatch(reserved: reserved), grants: grants))
    }

    /// `reserved`: rv's relayed ports and the ports published at boot.
    /// `asksAtTerminal`: a question waits for someone to put it
    /// (``onQuestion(_:)``) instead of opening the Mac's dialog.
    package static func start(
        hostSocket: String, project: String, layout: BoxProjectVMLayout, reserved: Set<Int>,
        activity: BoxActivity? = nil, asksAtTerminal: Bool = false
    ) -> BoxPortForwarder {
        let forwarder = BoxPortForwarder(
            hostSocket: hostSocket, projectName: (project as NSString).lastPathComponent, layout: layout,
            reserved: reserved, grants: BoxVMRecordFile.read(layout).forwardGrants, activity: activity,
            asksAtTerminal: asksAtTerminal)
        Thread.detachNewThread { [forwarder] in forwarder.pollLoop() }
        return forwarder
    }

    /// Where the one-line notes go (the attached sessions).
    package func onNote(_ note: @escaping @Sendable (String) -> Void) {
        state.withLock { $0.note = note }
    }

    /// A relay lane opened on `ports` (``BoxPortWatch/reserveLane(_:)``).
    package func reserveLane(_ ports: [Int]) {
        let actions = state.withLock { $0.watch.reserveLane(ports) }
        perform(actions)
    }

    /// The lane on `ports` closed.
    package func releaseLane(_ ports: [Int]) {
        state.withLock { $0.watch.releaseLane(ports) }
    }

    package func stop() {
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
    package func rest() { resting.store(true, ordering: .releasing) }

    /// The VM runs again: ask at once, then on the usual beat.
    package func wake() {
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
            let count = readSome(fd, &buffer)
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
                if asksAtTerminal {
                    state.withLock { $0.onQuestion }?()
                } else {
                    Thread.detachNewThread { [self] in askInDialog(port) }
                }
            case .open(let port, _):
                open(port)
            case .close(let port):
                state.withLock { $0.listeners.removeValue(forKey: port) }?.stop.fire()
            case .note(let line):
                note(line)
            }
        }
    }

    private func note(_ line: String) {
        state.withLock { $0.note }?(line)
    }

    // MARK: The question

    /// `ask` hears when there is a ``question()`` to put, one that came
    /// before it too.
    package func onQuestion(_ ask: @escaping @Sendable () -> Void) {
        let waiting = state.withLock { state -> Bool in
            state.onQuestion = ask
            return state.watch.pending != nil
        }
        if waiting { ask() }
    }

    /// The port to ask the owner about now, if any.
    package func question() -> Int? { state.withLock { $0.watch.question() } }

    /// The owner's answer about `port`. True when it opened a page to show.
    @discardableResult
    package func answered(_ port: Int, _ answer: BoxPortAnswer) -> Bool {
        let actions = state.withLock { state -> [BoxPortWatch.Action]? in
            guard state.watch.pending == port else { return nil }
            if let yes = answer.allows { state.grants.record(port, yes: yes) }
            return state.watch.answered(port, yes: answer.allows)
        }
        guard let actions else { return false }
        if let yes = answer.allows {
            BoxVMRecordFile.update(layout) { $0.recordForward(port, yes: yes) }
        }
        guard stopped.load(ordering: .acquiring) == false else { return false }
        perform(actions)
        return actions.contains(.open(port, browse: true)) && state.withLock { $0.listeners[port] != nil }
    }

    private func askInDialog(_ port: Int) {
        let yes = Self.dialog(projectName: projectName, port: port)
        guard answered(port, yes.map { $0 ? .yes : .no } ?? .none) else { return }
        let browser = Process()
        browser.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        browser.arguments = [BoxPortForward.url(port: port)]
        try? browser.run()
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

    // MARK: This side

    private func open(_ port: Int) {
        guard stopped.load(ordering: .acquiring) == false else { return }
        guard let fd = PublishRelay.bindLoopback(port: port) else {
            perform(state.withLock { $0.watch.openFailed(port) })
            return
        }
        let stop = ListenerStop()
        state.withLock { $0.listeners[port] = (fd, stop) }
        Thread.detachNewThread { [self] in acceptLoop(port: port, listener: fd, stop: stop) }
        // The line lands in the agent's screen. An ephemeral listener (an
        // agent's own server, a sign-in callback) is nothing to visit, so
        // it opens quietly.
        if BoxPortForward.isEphemeral(port) == false { note(BoxPortForward.openedLine(port: port)) }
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
