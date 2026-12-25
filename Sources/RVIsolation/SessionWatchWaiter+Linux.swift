#if os(Linux)
import CRVLinux
import Glibc
import RVIsolationCore

/// What a run's watch sleeps on between passes, as on the Mac: it wakes
/// when a process it knows ends, when the handshake or the admission pipe
/// has bytes, or after ``cap``. Linux has no event for a fork or an exec, so
/// what a run starts is found by the walk every ``walkEvery``. A box's run
/// is one helper of rv's, which starts at most the box holder.
///
/// Events are edge-triggered: a pipe at its end wakes the watch once.
/// Registration is best effort: a pid that is already gone only loses its
/// early wake, never the walk.
final class SessionWatchWaiter {
    /// The longest the watch sleeps with nothing happening.
    static let cap: Double = 0.05
    /// The longest the tree goes unwalked with no process event.
    static let walkEvery: Double = 1
    /// The shortest pass.
    static let floor: Double = 0.01

    private let events = OwnedDescriptor(epoll_create1(Int32(EPOLL_CLOEXEC)))
    /// `events` on loan; below 0 when it could not be made.
    private let queue: Int32
    private var watched: Set<pid_t> = []
    /// One for each process watched that was not gone already.
    private var processes = DescriptorStack()
    private var readers: Set<Int32> = []
    private var lastPass = ContinuousClock.now
    private var lastWalk = ContinuousClock.now
    private var processEvent = true

    init() {
        queue = switch events {
        case .some(let made): made.raw
        case .none: -1
        }
    }

    /// Wakes when each pid not watched yet ends.
    func watch(_ pids: Set<pid_t>) {
        guard queue >= 0 else { return }
        for pid in pids where pid > 1 && watched.insert(pid).inserted {
            guard let process = OwnedDescriptor(rv_linux_process_open(pid)) else { continue }
            add(process.raw)
            processes.push(process)
        }
    }

    /// Wakes when `fd` becomes readable or reaches EOF. A negative `fd` is
    /// ignored; a closed one drops out of the queue on its own.
    func watchRead(_ fd: Int32) {
        guard queue >= 0, fd >= 0, readers.insert(fd).inserted else { return }
        add(fd)
    }

    /// Stops waking on `fd` (before it is closed or handed on).
    func forgetRead(_ fd: Int32) {
        guard readers.remove(fd) != nil else { return }
        _ = epoll_ctl(queue, EPOLL_CTL_DEL, fd, nil)
    }

    private func add(_ descriptor: Int32) {
        var event = epoll_event()
        event.events = EPOLLIN.rawValue | EPOLLET.rawValue
        event.data.fd = descriptor
        _ = epoll_ctl(queue, EPOLL_CTL_ADD, descriptor, &event)
    }

    /// Sleeps until an event or `limit` seconds (``cap`` at most), but
    /// never returns sooner than ``floor`` after the last pass. True when an
    /// event ended the sleep, false when the time ran out.
    @discardableResult
    func wait(upTo limit: Double = SessionWatchWaiter.cap) -> Bool {
        let bound = max(0, min(limit, Self.cap))
        var woken = false
        if queue >= 0 {
            var events = [epoll_event](repeating: epoll_event(), count: 16)
            let count = Int(epoll_wait(queue, &events, Int32(events.count), Int32((bound * 1000).rounded(.up))))
            woken = count > 0
            if count > 0, events.prefix(count).contains(where: { readers.contains($0.data.fd) == false }) {
                processEvent = true
            }
        } else {
            processEvent = true
            usleep(UInt32(Self.floor * 1_000_000))
        }
        let rest = Duration.seconds(Self.floor) - (ContinuousClock.now - lastPass)
        if rest > .zero { usleep(UInt32(rest.components.attoseconds / 1_000_000_000_000)) }
        lastPass = ContinuousClock.now
        return woken
    }

    /// Whether this pass walks the process tree: after a known process
    /// ended, at least every ``walkEvery``, and always when the queue could
    /// not be made.
    func shouldWalk() -> Bool {
        guard processEvent || ContinuousClock.now - lastWalk >= .seconds(Self.walkEvery) else { return false }
        processEvent = false
        lastWalk = ContinuousClock.now
        return true
    }
}
#endif
