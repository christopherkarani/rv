import Containerization
import ContainerizationOCI
import Foundation
import RVMicroVMCore
import Synchronization

/// The VM's browser (``BoxBrowser``), seen from the holder: the guest
/// service's stdin and stdout. The holder starts it with the logins the
/// person shared, writes down what it says to keep, and passes every other
/// line to the people watching (`rv browser` on the Mac) and back.
///
/// Its picture stream never blocks the holder: a watcher that stops
/// reading is dropped by its own ``BoxConnection``, and the service sends
/// no new picture before the last was seen.
final class BoxBrowserGuest: Sendable {
    private struct State {
        var pending = Data()
        var watchers: [BoxConnection] = []
        /// Unfinished lines from each watcher.
        var typed: [ObjectIdentifier: Data] = [:]
    }

    /// The service only listens at first; Chromium starts when it is asked for.
    private static let readyLimit: Duration = .seconds(15)

    private let state = Mutex(State())
    private let store: BoxBrowserLoginStore
    private let activity: BoxActivity?
    private let ready = OneShot()
    let input: AsyncStream<Data>
    private let lines: AsyncStream<Data>.Continuation

    private init(store: BoxBrowserLoginStore, activity: BoxActivity?) {
        self.store = store
        self.activity = activity
        (input, lines) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
    }

    /// Starts the service as root, for the VM's whole life. Nil when it
    /// did not come up: the box runs without it, and an agent that asks
    /// hears so.
    static func start(
        container: LinuxContainer, store: BoxBrowserLoginStore, way: String?, activity: BoxActivity?
    ) async -> BoxBrowserGuest? {
        let guest = BoxBrowserGuest(store: store, activity: activity)
        var process = LinuxProcessConfiguration()
        process.arguments = BoxBrowser.arguments
        process.environmentVariables = ["PATH=\(MicroVMGuest.defaultPath)", "LANG=C.UTF-8"]
        process.workingDirectory = "/"
        process.user = User()
        process.capabilities = .allCapabilities
        process.terminal = false
        process.stdin = BoxBrowserInput(guest: guest)
        process.stdout = BoxBrowserOutput(guest: guest)
        process.stderr = CapturedOutput()
        // A file that does not read signs nothing in.
        let held = store.sites.reduce(into: [String: Any]()) { logins, site in
            logins[site] = store.login(site).flatMap { try? JSONSerialization.jsonObject(with: $0) }
        }
        guest.say([
            "mount": BoxBrowser.mount, "port": BoxBrowser.port, "logins": held, "ways": way.map { [$0] } ?? [],
        ])
        guard let service = try? await container.exec("rv-box-browser", configuration: process),
            (try? await service.start()) != nil
        else { return nil }
        // The service gone means no watcher will hear from it again.
        Task {
            _ = try? await service.wait()
            guest.ended()
        }
        Task {
            try? await Task.sleep(for: readyLimit)
            guest.ready.signal(false)
        }
        return await guest.ready.wait() ? guest : nil
    }

    /// A launch's proxy, by its session number; the browser goes out by
    /// the newest one that still answers.
    func addWay(_ session: Int, _ address: String?) {
        guard let address else { return }
        say(["do": "way", "id": "s\(session)", "url": address])
    }

    func dropWay(_ session: Int) { say(["do": "unway", "id": "s\(session)"]) }

    // MARK: Watching

    /// `connection` hears the service from now on, and its input goes there.
    func attach(_ connection: BoxConnection) {
        state.withLock { $0.watchers.append(connection) }
        say(["do": "hello"])
        connection.bind(browser: self)
    }

    /// False when `connection` was not watching.
    func detach(_ connection: BoxConnection) -> Bool {
        let was = state.withLock { state in
            let before = state.watchers.count
            state.watchers.removeAll { $0 === connection }
            state.typed[ObjectIdentifier(connection)] = nil
            return state.watchers.count != before
        }
        if was { say(["do": "bye"]) }
        return was
    }

    /// Bytes from a watcher, passed on a whole line at a time: two people
    /// watching never cut each other's lines.
    func hear(_ data: Data, from connection: BoxConnection) {
        state.withLock { state in
            let id = ObjectIdentifier(connection)
            var typed = state.typed[id] ?? Data()
            typed.append(data)
            guard let end = typed.lastIndex(of: 0x0a) else {
                state.typed[id] = typed.count <= 1 << 20 ? typed : Data()
                return
            }
            lines.yield(Data(typed[...end]))
            state.typed[id] = Data(typed[typed.index(after: end)...])
        }
    }

    // MARK: The service's lines

    fileprivate func said(_ data: Data) {
        var whole: [Data] = []
        state.withLock { state in
            state.pending.append(data)
            while let end = state.pending.firstIndex(of: 0x0a) {
                whole.append(Data(state.pending[...end]))
                state.pending = Data(state.pending[state.pending.index(after: end)...])
            }
            if state.pending.count > BoxBrowser.maximumLineBytes { state.pending = Data() }
        }
        for line in whole { handle(line) }
    }

    private func handle(_ line: Data) {
        // Pictures are most of what comes; only the rare lines are read.
        if line.starts(with: Data(#"{"ready""#.utf8)) {
            ready.signal(true)
            return
        }
        if line.starts(with: Data(#"{"keep""#.utf8)) {
            guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                let keep = message["keep"] as? [String: Any], let site = keep["site"] as? String
            else { return }
            let login = (keep["login"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            if store.set(site, login: login) == false {
                report("could not write the browser's logins")
            }
            return
        }
        let watchers = state.withLock { $0.watchers }
        guard watchers.isEmpty == false else { return }
        activity?.touch()
        for frame in BoxAttachFrame.chunked(Array(line), BoxAttachFrame.stdout) {
            for watcher in watchers { _ = watcher.send(frame) }
        }
    }

    private func ended() {
        ready.signal(false)
        lines.finish()
        let watchers = state.withLock { state in
            defer { state.watchers = [] }
            return state.watchers
        }
        for watcher in watchers {
            _ = watcher.send(.exit(0))
            watcher.shutdown()
        }
    }

    private func say(_ message: [String: Any]) {
        guard var line = try? JSONSerialization.data(withJSONObject: message) else { return }
        line.append(0x0a)
        lines.yield(line)
    }
}

private struct BoxBrowserInput: ReaderStream {
    let guest: BoxBrowserGuest
    func stream() -> AsyncStream<Data> { guest.input }
}

private struct BoxBrowserOutput: Writer {
    let guest: BoxBrowserGuest
    func write(_ data: Data) throws { guest.said(data) }
    func close() throws {}
}
