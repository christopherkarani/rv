#if os(macOS)
import Darwin

/// Every process a Seatbelt run's watch can see: the leader's descendants,
/// followed into sessions of their own, and the leader's group. The watch
/// kills them all when the run ends, except a box holder (``BoxHolderSpare``).
func visibleSessionPIDs(root: pid_t) -> Set<pid_t> {
    var found: Set<pid_t> = []
    var pending = [root]
    var seen = Set<pid_t>()
    while let pid = pending.popLast() {
        guard pid > 1, seen.insert(pid).inserted else { continue }
        found.insert(pid)
        for child in listedPIDs(proc_listchildpids, pid) {
            pending.append(child)
        }
    }
    for member in listedPIDs(proc_listpgrppids, root) {
        found.insert(member)
    }
    return found
}

/// `proc_listchildpids` and `proc_listpgrppids` return a pid count, not
/// bytes like `proc_listpids`.
func listedPIDs(
    _ call: (pid_t, UnsafeMutableRawPointer?, Int32) -> Int32,
    _ pid: pid_t
) -> [pid_t] {
    let capacity = 512
    var buffer = [Int32](repeating: 0, count: capacity)
    let listed = buffer.withUnsafeMutableBytes { raw -> Int32 in
        guard let base = raw.baseAddress else { return -1 }
        return call(pid, base, Int32(raw.count))
    }
    guard listed > 0 else { return [] }
    let count = min(Int(listed), capacity)
    return buffer.prefix(count).compactMap { value in
        value > 1 ? pid_t(value) : nil
    }
}
#endif

#if os(macOS)
/// What a run's watch sleeps on between passes (19 Dec 2026: the watch
/// used to wake every 10 ms and walk the process tree each time, about 3%
/// of a core per open box). It now sleeps until something happens: a
/// process it knows forks, execs or exits, the handshake or the admission
/// pipe has bytes, or ``cap`` passes (cancels and the legacy door have no
/// descriptor; the cap is their latency, kept short so a cancel's kill
/// budget is not spent waiting). The tree walk, the costly part, runs
/// only after a process event or every ``walkEvery`` (``shouldWalk``).
/// Busy runs still pass at most every ``floor``, as before.
///
/// Process events are edge-triggered (`EV_CLEAR`): a pipe at EOF wakes the
/// watch once, not on every pass. Registration is best effort: a pid that
/// is already gone or not ours only loses its early wake, never the walk.
final class SessionWatchWaiter {
    /// The longest the watch sleeps with nothing happening.
    static let cap: Double = 0.05
    /// The longest the tree goes unwalked with no process event.
    static let walkEvery: Double = 1
    /// The shortest pass, as the old fixed sleep.
    static let floor: Double = 0.01

    private static let processEvents = UInt32(truncatingIfNeeded: NOTE_FORK)
        | UInt32(truncatingIfNeeded: NOTE_EXEC) | UInt32(truncatingIfNeeded: NOTE_EXIT)

    private let queue: Int32
    private var watched: Set<pid_t> = []
    private var readers: Set<Int32> = []
    private var lastPass = ContinuousClock.now
    private var lastWalk = ContinuousClock.now
    private var processEvent = true

    init() {
        queue = kqueue()
        if queue >= 0 { _ = fcntl(queue, F_SETFD, FD_CLOEXEC) }
    }

    deinit {
        if queue >= 0 { close(queue) }
    }

    /// Wakes on fork, exec and exit of each pid not watched yet.
    func watch(_ pids: Set<pid_t>) {
        guard queue >= 0 else { return }
        for pid in pids.subtracting(watched) where pid > 1 {
            watched.insert(pid)
            var change = kevent(
                ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_CLEAR),
                fflags: Self.processEvents, data: 0, udata: nil)
            _ = kevent(queue, &change, 1, nil, 0, nil)
        }
    }

    /// Wakes when `fd` becomes readable or reaches EOF. A negative `fd` is
    /// ignored; a closed one drops out of the queue on its own.
    func watchRead(_ fd: Int32) {
        guard queue >= 0, fd >= 0, readers.insert(fd).inserted else { return }
        var change = kevent(
            ident: UInt(fd), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD | EV_CLEAR),
            fflags: 0, data: 0, udata: nil)
        _ = kevent(queue, &change, 1, nil, 0, nil)
    }

    /// Stops waking on `fd` (before it is closed or handed on).
    func forgetRead(_ fd: Int32) {
        guard queue >= 0, readers.remove(fd) != nil else { return }
        var change = kevent(
            ident: UInt(fd), filter: Int16(EVFILT_READ), flags: UInt16(EV_DELETE), fflags: 0, data: 0, udata: nil)
        _ = kevent(queue, &change, 1, nil, 0, nil)
    }

    /// Sleeps until an event or `limit` seconds (``cap`` at most), but
    /// never returns sooner than ``floor`` after the last pass.
    func wait(upTo limit: Double = SessionWatchWaiter.cap) {
        let bound = max(0, min(limit, Self.cap))
        if queue >= 0 {
            var events = Array(repeating: kevent(), count: 16)
            var timeout = timespec(tv_sec: Int(bound), tv_nsec: Int((bound - Double(Int(bound))) * 1e9))
            let count = kevent(queue, nil, 0, &events, Int32(events.count), &timeout)
            if count > 0, events.prefix(Int(count)).contains(where: { $0.filter == Int16(EVFILT_PROC) }) {
                processEvent = true
            }
        } else {
            processEvent = true
            usleep(UInt32(Self.floor * 1_000_000))
        }
        let since = ContinuousClock.now - lastPass
        let floor = Duration.milliseconds(Int(Self.floor * 1000))
        if since < floor {
            let rest = floor - since
            usleep(UInt32(max(0, rest.components.attoseconds / 1_000_000_000_000)))
        }
        lastPass = ContinuousClock.now
    }

    /// Whether this pass walks the process tree: after a fork, exec or
    /// exit of a known process, at least every ``walkEvery``, and always
    /// when the queue could not be made.
    func shouldWalk() -> Bool {
        let due = ContinuousClock.now - lastWalk >= .milliseconds(Int(Self.walkEvery * 1000))
        guard processEvent || due else { return false }
        processEvent = false
        lastWalk = ContinuousClock.now
        return true
    }
}
#endif
