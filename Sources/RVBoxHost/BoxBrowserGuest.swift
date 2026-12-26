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
package final class BoxBrowserGuest: Sendable {
    /// Who watches, and the unfinished lines of both sides.
    struct State {
        private(set) var watchers: [BoxConnection] = []
        private var pending = Data()
        private var typed: [ObjectIdentifier: Data] = [:]

        mutating func add(_ connection: BoxConnection) { watchers.append(connection) }

        /// False when `connection` was not watching.
        mutating func remove(_ connection: BoxConnection) -> Bool {
            typed[ObjectIdentifier(connection)] = nil
            guard let index = watchers.firstIndex(where: { $0 === connection }) else { return false }
            watchers.remove(at: index)
            return true
        }

        mutating func removeAll() -> [BoxConnection] {
            defer { watchers = [] }
            return watchers
        }

        /// The whole lines `connection` has typed, once there are any.
        mutating func wholeLines(_ data: Data, from connection: BoxConnection) -> Data? {
            let id = ObjectIdentifier(connection)
            var held = typed[id] ?? Data()
            held.append(data)
            guard let end = held.lastIndex(of: 0x0a) else {
                typed[id] = held.count <= 1 << 20 ? held : Data()
                return nil
            }
            typed[id] = Data(held[held.index(after: end)...])
            return Data(held[...end])
        }

        /// The whole lines the service has said with `data`.
        mutating func wholeLines(said data: Data) -> [Data] {
            var whole: [Data] = []
            pending.append(data)
            while let end = pending.firstIndex(of: 0x0a) {
                whole.append(Data(pending[...end]))
                pending = Data(pending[pending.index(after: end)...])
            }
            if pending.count > BoxBrowser.maximumLineBytes { pending = Data() }
            return whole
        }
    }

    /// The service's first line. A login is a site's JSON as text: what is
    /// in one is between the service and its file.
    private struct Start: Encodable {
        var mount = BoxBrowser.mount
        var port = BoxBrowser.port
        var logins: [String: String]
        var ways: [String]
    }

    private struct Order: Encodable {
        var `do`: String
        var id: String?
        var url: String?
    }

    /// A login to write down, or to delete when it is null.
    private struct Kept: Decodable {
        struct Login: Decodable {
            var site: String
            var login: String?
        }
        var keep: Login
    }

    /// The service only listens at first; Chromium starts when it is asked for.
    private static let readyLimit: Duration = .seconds(15)

    private let state = Mutex(State())
    private let store: BoxBrowserLoginStore
    private let activity: BoxActivity?
    private let ready = OneShot()
    private let input: AsyncStream<Data>
    private let lines: AsyncStream<Data>.Continuation

    private init(store: BoxBrowserLoginStore, activity: BoxActivity?) {
        self.store = store
        self.activity = activity
        (input, lines) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
    }

    /// Starts the service as root, for the VM's whole life, in the process
    /// `make` gives. It goes out by `request`'s proxy and keeps its time
    /// zone, as the agent does. Nil when it did not come up: the box runs without it,
    /// and an agent that asks hears so.
    package static func start(
        store: BoxBrowserLoginStore, for request: BoxAttachRequest, activity: BoxActivity?,
        make: (BoxGuestCommand) async throws -> any BoxGuestProcess
    ) async -> BoxBrowserGuest? {
        let guest = BoxBrowserGuest(store: store, activity: activity)
        var command = BoxGuestCommand(name: "rv-box-browser", arguments: BoxBrowser.arguments)
        command.account = .root
        command.environment = ["PATH=\(MicroVMGuest.defaultPath)", "LANG=C.UTF-8"]
            + request.environment.filter { $0.hasPrefix("TZ=") }
        command.input = guest.input
        command.output = ServiceLines(guest: guest)
        command.errors = CapturedOutput()
        guest.say(Start(
            logins: store.sites.reduce(into: [:]) { logins, site in
                logins[site] = store.login(site).map { String(decoding: $0, as: UTF8.self) }
            },
            ways: request.proxyAddress.map { [$0] } ?? []))
        guard let service = try? await make(command),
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
        say(Order(do: "way", id: "s\(session)", url: address))
    }

    func dropWay(_ session: Int) { say(Order(do: "unway", id: "s\(session)")) }

    // MARK: Watching

    /// `connection` hears the service from now on, and its input goes there.
    func attach(_ connection: BoxConnection) {
        state.withLock { $0.add(connection) }
        say(Order(do: "hello"))
        connection.bind(browser: self)
    }

    /// False when `connection` was not watching.
    func detach(_ connection: BoxConnection) -> Bool {
        let was = state.withLock { $0.remove(connection) }
        if was { say(Order(do: "bye")) }
        return was
    }

    /// Bytes from a watcher, passed on a whole line at a time: two people
    /// watching never cut each other's lines.
    func hear(_ data: Data, from connection: BoxConnection) {
        state.withLock { state in
            if let whole = state.wholeLines(data, from: connection) { lines.yield(whole) }
        }
    }

    // MARK: The service's lines

    fileprivate func said(_ data: Data) {
        for line in state.withLock({ $0.wholeLines(said: data) }) { handle(line) }
    }

    private func handle(_ line: Data) {
        // Pictures are most of what comes; only the rare lines are read.
        if line.starts(with: Data(#"{"ready""#.utf8)) {
            ready.signal(true)
            return
        }
        if line.starts(with: Data(#"{"keep""#.utf8)) {
            guard let keep = (try? JSONDecoder().decode(Kept.self, from: line))?.keep else { return }
            if store.set(keep.site, login: keep.login.map { Data($0.utf8) }) == false {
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
        let watchers = state.withLock { $0.removeAll() }
        for watcher in watchers {
            _ = watcher.send(.exit(0))
            watcher.shutdown()
        }
    }

    private func say(_ message: some Encodable) {
        guard var line = try? JSONEncoder().encode(message) else { return }
        line.append(0x0a)
        lines.yield(line)
    }
}

private struct ServiceLines: BoxOutputSink {
    let guest: BoxBrowserGuest
    func write(_ data: Data) throws { guest.said(data) }
    func close() throws {}
}
