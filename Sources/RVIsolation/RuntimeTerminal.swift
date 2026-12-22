#if os(macOS)
import Darwin
import Foundation
import RVDomain
import RVIsolationCore

/// Test-only PTY-open failure stage. Request-scoped like
/// `RuntimeSpawnFault`: a global flag would fail parallel sibling opens
/// that share this process. Production leaves this nil.
enum TerminalOpenFault: Equatable, Sendable {
    case master
    case grant
    case unlock
    case slaveName
    case slaveOpen
    case configure
    case stopPipe
}

/// One notice the single PTY reader fans out. Bytes are unmodified master output.
enum TerminalNotice: Sendable, Equatable {
    case replayBegin(batch: UUID, truncated: Bool, byteCount: Int)
    case replay(sequence: Int64, bytes: Data)
    case replayEnd(batch: UUID)
    case output(sequence: Int64, bytes: Data)
    case inputOwner(Bool)
    case window(rows: Int, columns: Int)
    /// `timedOutAfter` is the host's deadline in seconds when that
    /// deadline stopped the runtime; nil for every other end.
    case exited(Int32, timedOutAfter: UInt64? = nil)
    case overflow
}

enum TerminalControlError: Error, Equatable, Sendable {
    case unavailable
    case busy
    case limit
    case invalid
    /// A prefix of the input was written before the master failed.
    case prefixCommitted
}

/// Host-owned PTY for one runtime.
///
/// The master stays in this process. The child receives the slave as stdin,
/// stdout, and stderr through `posix_spawn` file actions after
/// `POSIX_SPAWN_SETSID`. `rv-pty-claim` then makes the slave the controlling
/// terminal and the foreground group before Seatbelt starts. Seatbelt still
/// denies `setsid` and `setpgid`, so the agent cannot leave the process
/// group RV records.
///
/// This object is the only reader of the master. Client sockets never receive
/// the descriptor. Closing a client does not close the master. Closing the
/// workspace host does: the PTY dies with this process, and crash recovery
/// reclaims the process group without rebuilding the byte stream.
//
// @unchecked: NSCondition is load-bearing (reader fan-out with predicate
// waits and broadcasts across subscribe/emit/detach). All mutable state is
// only touched while holding `condition`.
final class RuntimeTerminal: @unchecked Sendable {
    private let condition = NSCondition()
    private var master: Int32
    /// Keeps the slave open until the child has its own descriptor. Closing the
    /// last slave resets termios and the window on Darwin.
    private var heldSlave: Int32
    private var stopRead: Int32
    private var stopWrite: Int32
    private var rows: Int
    private var columns: Int
    private var replay = TerminalReplayBuffer()
    private var replayTruncated = false
    private var nextSequence: Int64 = 1
    private var subscribers: [UUID: Subscriber] = [:]
    /// Some client attached once. Until then the runtime is still being
    /// started by the rv that launched it, never left.
    private var everSubscribed = false
    /// Clients whose flush thread is inside `emit`. Detach waits for this set
    /// to drop the id, and subscribe rejects it until then.
    private var flushing: Set<UUID> = []
    private var inputOwner: UUID?
    /// Three independent axes: the master can close while the runtime still
    /// runs, and the reader can stop (EOF) while the master stays open.
    private var exitPhase = ExitPhase.running
    /// Set once, by `finish`, before any exit notice is queued.
    private var exitTimedOutAfter: UInt64?
    private var readerPhase = ReaderPhase.notStarted
    private var masterPhase = MasterPhase.open
    let slavePath: String

    private init(
        master: Int32,
        heldSlave: Int32,
        stopRead: Int32,
        stopWrite: Int32,
        slavePath: String,
        rows: Int,
        columns: Int
    ) {
        self.master = master
        self.heldSlave = heldSlave
        self.stopRead = stopRead
        self.stopWrite = stopWrite
        self.slavePath = slavePath
        self.rows = rows
        self.columns = columns
    }

    /// Allocates a PTY, configures termios and the initial window, and keeps
    /// only the master. The slave path is opened again by the child.
    static func open(rows: Int, columns: Int, openFault: TerminalOpenFault? = nil) -> RuntimeTerminal? {
        func injected(_ fault: TerminalOpenFault) -> Bool { fault == openFault }
        guard TerminalStreamLimits.accepts(rows: rows, columns: columns) else { return nil }
        if injected(.master) { return nil }
        var master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard master >= 0 else { return nil }
        guard relocateDescriptor(&master, above: 16) else {
            Darwin.close(master)
            return nil
        }
        if injected(.grant) {
            Darwin.close(master)
            return nil
        }
        guard grantpt(master) == 0 else {
            Darwin.close(master)
            return nil
        }
        if injected(.unlock) {
            Darwin.close(master)
            return nil
        }
        guard unlockpt(master) == 0 else {
            Darwin.close(master)
            return nil
        }
        if injected(.slaveName) {
            Darwin.close(master)
            return nil
        }
        var name = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard ptsname_r(master, &name, name.count) == 0 else {
            Darwin.close(master)
            return nil
        }
        let slavePath = String(nulTerminated: name)
        if injected(.slaveOpen) {
            Darwin.close(master)
            return nil
        }
        var slave = slavePath.withCString { Darwin.open($0, O_RDWR | O_NOCTTY | O_CLOEXEC) }
        guard slave >= 0 else {
            Darwin.close(master)
            return nil
        }
        guard relocateDescriptor(&slave, above: 16) else {
            Darwin.close(slave)
            Darwin.close(master)
            return nil
        }
        if injected(.configure) {
            Darwin.close(slave)
            Darwin.close(master)
            return nil
        }
        guard configureSlave(slave), applyWindow(rows: rows, columns: columns, fd: slave),
            applyWindow(rows: rows, columns: columns, fd: master)
        else {
            Darwin.close(slave)
            Darwin.close(master)
            return nil
        }
        if injected(.stopPipe) {
            Darwin.close(slave)
            Darwin.close(master)
            return nil
        }
        var ends: [Int32] = [-1, -1]
        let piped = ends.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return pipe(base)
        }
        guard piped == 0 else {
            Darwin.close(slave)
            Darwin.close(master)
            return nil
        }
        var stopRead = ends[0]
        var stopWrite = ends[1]
        guard fcntl(stopRead, F_SETFD, FD_CLOEXEC) >= 0,
            fcntl(stopWrite, F_SETFD, FD_CLOEXEC) >= 0,
            relocateDescriptor(&stopRead, above: 16),
            relocateDescriptor(&stopWrite, above: 16),
            setNonblocking(master)
        else {
            Darwin.close(stopRead)
            Darwin.close(stopWrite)
            Darwin.close(slave)
            Darwin.close(master)
            return nil
        }
        return RuntimeTerminal(
            master: master,
            heldSlave: slave,
            stopRead: stopRead,
            stopWrite: stopWrite,
            slavePath: slavePath,
            rows: rows,
            columns: columns
        )
    }

    var masterFD: Int32 {
        condition.lock()
        let fd = masterPhase == .closed ? -1 : master
        condition.unlock()
        return fd
    }

    var hasSubscribers: Bool {
        condition.lock()
        let value = subscribers.isEmpty == false
        condition.unlock()
        return value
    }

    /// Attached once, and nobody is attached now: the window that showed
    /// it closed, or its rv died. Not while its launch has yet to attach
    /// (22 Dec 2026: a box that took over six seconds to boot was hung up
    /// before its rv attached, so Codex and OpenCode never started).
    var wasLeft: Bool {
        condition.lock()
        let value = everSubscribed && subscribers.isEmpty
        condition.unlock()
        return value
    }

    /// No client has attached yet.
    var neverAttached: Bool {
        condition.lock()
        let value = everSubscribed == false
        condition.unlock()
        return value
    }

    var hasInputOwner: Bool {
        condition.lock()
        let value = inputOwner != nil
        condition.unlock()
        return value
    }

    /// True once `finish` ran, which is before the exit notice is queued.
    /// Facts consult this (not just the watch flag) so a listed runtime
    /// never reports running after its exit was delivered.
    var hasExited: Bool {
        condition.lock()
        let value = exitPhase.hasFinished
        condition.unlock()
        return value
    }

    var replayByteCount: Int {
        condition.lock()
        let value = replay.byteCount
        condition.unlock()
        return value
    }

    func window() -> (rows: Int, columns: Int) {
        condition.lock()
        let value = (rows, columns)
        condition.unlock()
        return value
    }

    /// Foreground process group, read from the master.
    ///
    /// The parent is outside the child's session, so `TIOCSPGRP` here cannot
    /// install the group. `rv-pty-claim` does that on the slave. A live child
    /// whose group is not its own pid fails the launch.
    func foregroundProcessGroup() -> pid_t? {
        condition.lock()
        let fd = masterPhase == .closed ? -1 : master
        condition.unlock()
        guard fd >= 0 else { return nil }
        var group: pid_t = -1
        let read = ioctl(fd, TIOCGPGRP, &group) == 0 && group > 1
        return read ? group : nil
    }

    func startReader() {
        condition.lock()
        if masterPhase == .closed || readerPhase != .notStarted {
            condition.unlock()
            return
        }
        readerPhase = .running
        let held = heldSlave
        heldSlave = -1
        condition.unlock()
        if held >= 0 { Darwin.close(held) }
        let thread = Thread { [self] in
            self.readLoop()
            self.condition.lock()
            self.readerPhase = .stopped
            self.condition.broadcast()
            self.condition.unlock()
        }
        thread.name = "rv-pty-reader"
        thread.start()
    }

    /// Drains the master, then tells subscribers the runtime exited.
    /// Further attaches still see replay plus the exit status.
    func finish(status: Int32?, timedOutAfter: UInt64? = nil) {
        condition.lock()
        guard exitPhase == .running else {
            condition.unlock()
            return
        }
        exitPhase = .draining(status: status)
        exitTimedOutAfter = timedOutAfter
        if inputOwner != nil {
            inputOwner = nil
            enqueueOwnerLocked(false)
        }
        condition.unlock()
        shutdownMaster()
        condition.lock()
        if case .draining(let status) = exitPhase {
            exitPhase = .delivered(status: status)
            let notice = TerminalNotice.exited(status ?? -1, timedOutAfter: exitTimedOutAfter)
            for subscriber in subscribers.values where subscriber.dropped == false && subscriber.stopped == false {
                subscriber.chunks.append(notice)
            }
            condition.broadcast()
        }
        condition.unlock()
    }

    func shutdownMaster() {
        condition.lock()
        if masterPhase != .open {
            while masterPhase != .closed {
                condition.wait()
            }
            condition.unlock()
            return
        }
        masterPhase = .shuttingDown
        let wake = stopWrite
        let started = readerPhase != .notStarted
        condition.unlock()
        if wake >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(wake, &byte, 1)
        }
        if started {
            condition.lock()
            while readerPhase != .stopped {
                condition.wait()
            }
            condition.unlock()
        }
        condition.lock()
        let fd = master
        let stopR = stopRead
        let stopW = stopWrite
        let held = heldSlave
        master = -1
        stopRead = -1
        stopWrite = -1
        heldSlave = -1
        masterPhase = .closed
        condition.broadcast()
        condition.unlock()
        if fd >= 0 { Darwin.close(fd) }
        if stopR >= 0 { Darwin.close(stopR) }
        if stopW >= 0 { Darwin.close(stopW) }
        if held >= 0 { Darwin.close(held) }
    }

    /// Attaches a client to replay plus live output. When a subscriber falls
    /// behind, the flush loop emits `.overflow` and drops it; the same client
    /// id may subscribe again to resume from replay (see
    /// `WorkspaceClient.resubscribeTerminal`).
    func subscribe(
        client: UUID,
        emit: @escaping @Sendable (TerminalNotice) -> Bool,
        windowNotices: Bool = false,
        replayBatches: Bool = true
    ) -> Result<Void, TerminalControlError> {
        condition.lock()
        if flushing.contains(client) {
            condition.unlock()
            return .failure(.busy)
        }
        if subscribers[client] != nil {
            condition.unlock()
            return .failure(.invalid)
        }
        if subscribers.count >= TerminalStreamLimits.maximumSubscribers {
            condition.unlock()
            return .failure(.limit)
        }
        let subscriber = Subscriber(id: client, emit: emit, windowNotices: windowNotices, replayBatches: replayBatches)
        subscriber.replayTruncated = replayTruncated
        for chunk in replay.chunks {
            subscriber.chunks.append(.replay(sequence: chunk.sequence, bytes: chunk.bytes))
            subscriber.queuedBytes += chunk.bytes.count
        }
        if case .delivered(let status) = exitPhase {
            subscriber.chunks.append(.exited(status ?? -1, timedOutAfter: exitTimedOutAfter))
        }
        subscribers[client] = subscriber
        everSubscribed = true
        condition.unlock()
        let terminal = self
        let thread = Thread {
            terminal.flushLoop(subscriber)
        }
        thread.name = "rv-pty-subscriber"
        thread.start()
        return .success(())
    }

    /// Replaces the queue with the current replay, then lets the subscriber read.
    /// Bytes that arrive before the first flush trim the oldest retained output
    /// instead of declaring the subscriber slow.
    func activate(client: UUID) {
        condition.lock()
        guard let subscriber = subscribers[client], subscriber.stopped == false else {
            condition.unlock()
            return
        }
        subscriber.chunks.removeAll()
        subscriber.queuedBytes = 0
        subscriber.replayBatch = UUID()
        subscriber.replayTruncated = replayTruncated
        for chunk in replay.chunks {
            subscriber.chunks.append(.replay(sequence: chunk.sequence, bytes: chunk.bytes))
            subscriber.queuedBytes += chunk.bytes.count
        }
        if case .delivered(let status) = exitPhase {
            subscriber.chunks.append(.exited(status ?? -1, timedOutAfter: exitTimedOutAfter))
        }
        subscriber.deliver = true
        condition.broadcast()
        condition.unlock()
    }

    func detach(client: UUID) {
        condition.lock()
        if let subscriber = subscribers.removeValue(forKey: client) {
            subscriber.stopped = true
        }
        if inputOwner == client {
            inputOwner = nil
            enqueueOwnerLocked(false)
        }
        condition.broadcast()
        while flushing.contains(client) {
            condition.wait()
        }
        condition.unlock()
    }

    func acquireInput(client: UUID) -> Result<Void, TerminalControlError> {
        condition.lock()
        guard let subscriber = subscribers[client], subscriber.stopped == false else {
            condition.unlock()
            return .failure(.unavailable)
        }
        if exitPhase.hasFinished {
            condition.unlock()
            return .failure(.unavailable)
        }
        if let inputOwner, inputOwner != client {
            condition.unlock()
            return .failure(.busy)
        }
        let changed = inputOwner != client
        inputOwner = client
        if changed { enqueueOwnerLocked(true) }
        condition.broadcast()
        condition.unlock()
        return .success(())
    }

    func releaseInput(client: UUID) -> Result<Void, TerminalControlError> {
        condition.lock()
        guard inputOwner == client else {
            condition.unlock()
            return .success(())
        }
        inputOwner = nil
        enqueueOwnerLocked(false)
        condition.broadcast()
        condition.unlock()
        return .success(())
    }

    func writeInput(client: UUID, bytes: Data) -> Result<Void, TerminalControlError> {
        guard bytes.isEmpty == false, bytes.count <= TerminalStreamLimits.maximumInputBytes else {
            return .failure(.invalid)
        }
        condition.lock()
        if masterPhase == .closed || exitPhase.hasFinished || master < 0 {
            condition.unlock()
            return .failure(.unavailable)
        }
        guard inputOwner == client else {
            condition.unlock()
            return .failure(.busy)
        }
        let fd = Darwin.dup(master)
        condition.unlock()
        guard fd >= 0 else { return .failure(.unavailable) }
        defer { Darwin.close(fd) }
        switch writeAll(fd: fd, bytes: bytes) {
        case .flushed:
            return .success(())
        case .failed:
            return .failure(.unavailable)
        case .prefixCommitted:
            return .failure(.prefixCommitted)
        }
    }

    func resize(client: UUID, rows: Int, columns: Int) -> Result<Void, TerminalControlError> {
        guard TerminalStreamLimits.accepts(rows: rows, columns: columns) else {
            return .failure(.invalid)
        }
        condition.lock()
        guard masterPhase != .closed, master >= 0 else {
            condition.unlock()
            return .failure(.unavailable)
        }
        guard inputOwner == client else {
            condition.unlock()
            return .failure(.busy)
        }
        // Keep the lease and PTY check atomic with the ioctl. A release or
        // takeover cannot authorize a resize from a previous lease epoch.
        guard Self.applyWindow(rows: rows, columns: columns, fd: master) else {
            condition.unlock()
            return .failure(.unavailable)
        }
        self.rows = rows
        self.columns = columns
        enqueueWindowLocked(rows: rows, columns: columns)
        // Every other chunk-append site broadcasts: a parked flush loop
        // waits on this condition and would miss the notice on an idle PTY.
        condition.broadcast()
        condition.unlock()
        return .success(())
    }

    private func enqueueOwnerLocked(_ owned: Bool) {
        let notice = TerminalNotice.inputOwner(owned)
        for subscriber in subscribers.values where subscriber.dropped == false && subscriber.stopped == false {
            subscriber.chunks.append(notice)
        }
    }

    /// Publishes actual PTY dimensions to opted-in subscribers only. Older
    /// subscribers fail closed on unknown stream ops, so they are skipped.
    private func enqueueWindowLocked(rows: Int, columns: Int) {
        let notice = TerminalNotice.window(rows: rows, columns: columns)
        for subscriber in subscribers.values
            where subscriber.windowNotices && subscriber.dropped == false && subscriber.stopped == false {
            subscriber.chunks.append(notice)
        }
    }

    private func readLoop() {
        while true {
            condition.lock()
            let masterFD = master
            let wakeFD = stopRead
            let stopping = masterPhase != .open
            condition.unlock()
            // `shutdownMaster` leaves `.open` and waits for this thread
            // before it closes the master. Every return below drains that fd
            // first, so the last slave bytes are copied before the close.
            guard masterFD >= 0, wakeFD >= 0 else { return }
            if stopping {
                drainMaster(masterFD)
                return
            }
            var polls = [
                pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: masterFD, events: Int16(POLLIN), revents: 0),
            ]
            let waited = poll(&polls, nfds_t(polls.count), -1)
            if waited < 0 {
                if errno == EINTR { continue }
                drainMaster(masterFD)
                return
            }
            if polls[1].revents != 0 {
                switch readMaster(masterFD) {
                case .data, .interrupted:
                    continue
                case .again:
                    break
                case .eof:
                    drainMaster(masterFD)
                    return
                }
            }
            if polls[0].revents != 0 {
                drainMaster(masterFD)
                return
            }
        }
    }

    private enum MasterRead {
        case data
        case interrupted
        case again
        case eof
    }

    private func readMaster(_ fd: Int32) -> MasterRead {
        var buffer = [UInt8](repeating: 0, count: TerminalStreamLimits.readChunkBytes)
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.read(fd, base, raw.count)
        }
        if count > 0 {
            publish(Data(buffer.prefix(count)))
            return .data
        }
        if count < 0, errno == EINTR { return .interrupted }
        if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { return .again }
        return .eof
    }

    private func drainMaster(_ fd: Int32) {
        while terminalDrainShouldContinue(masterRead(readMaster(fd))) {}
    }

    private func masterRead(_ read: MasterRead) -> TerminalMasterRead {
        switch read {
        case .data: .data
        case .interrupted: .interrupted
        case .again: .wouldBlock
        case .eof: .end
        }
    }

    private func publish(_ data: Data) {
        guard data.isEmpty == false else { return }
        condition.lock()
        waitForRoomLocked(incoming: data.count)
        if masterPhase == .closed || exitPhase.isDelivered {
            condition.unlock()
            return
        }
        guard nextSequence < Int64.max else {
            condition.unlock()
            return
        }
        let sequence = nextSequence
        nextSequence += 1
        var cursor = nextSequence
        if replay.byteCount + data.count > TerminalStreamLimits.replayBytes {
            replayTruncated = true
        }
        replay.append(
            sequence: sequence,
            bytes: data,
            limit: TerminalStreamLimits.replayBytes,
            nextSequence: &cursor
        )
        nextSequence = cursor
        let notice = TerminalNotice.output(sequence: sequence, bytes: data)
        for subscriber in subscribers.values where subscriber.stopped == false && subscriber.dropped == false {
            if subscriber.primed == false {
                subscriber.chunks.append(notice)
                subscriber.queuedBytes += data.count
                trimUnprimed(subscriber)
                continue
            }
            switch TerminalQueue.decide(
                queued: subscriber.queuedBytes,
                incoming: data.count,
                limit: TerminalStreamLimits.subscriberQueueBytes
            ) {
            case .queued(let bytes):
                subscriber.chunks.append(notice)
                subscriber.queuedBytes = bytes
            case .overflow:
                subscriber.dropped = true
                subscriber.chunks.removeAll()
                subscriber.queuedBytes = 0
                subscriber.chunks.append(.overflow)
            }
        }
        condition.broadcast()
        condition.unlock()
    }

    /// A burst (Pi reprints its whole screen history on quit: 83 KB in
    /// under half a second) outruns any reader for a moment. The PTY read
    /// waits for a subscriber that is still taking output, up to
    /// `subscriberStallSeconds`, so the agent's own writes slow down
    /// instead of the window being dropped. A subscriber that stopped
    /// reading is still dropped once that time runs out.
    private func waitForRoomLocked(incoming: Int) {
        let limit = TerminalStreamLimits.subscriberQueueBytes
        let deadline = Date(timeIntervalSinceNow: TerminalStreamLimits.subscriberStallSeconds)
        while masterPhase != .closed, exitPhase.isDelivered == false,
            subscribers.values.contains(where: { subscriber in
                subscriber.primed && subscriber.stopped == false && subscriber.dropped == false
                    && subscriber.queuedBytes > 0 && subscriber.queuedBytes + incoming > limit
            })
        {
            guard condition.wait(until: deadline) else { return }
        }
    }

    private func flushLoop(_ subscriber: Subscriber) {
        while true {
            condition.lock()
            while subscriber.deliver == false && subscriber.stopped == false {
                condition.wait()
            }
            if subscriber.stopped {
                condition.unlock()
                return
            }
            while subscriber.chunks.isEmpty && subscriber.primed
                && subscriber.dropped == false && subscriber.stopped == false {
                condition.wait()
            }
            if subscriber.stopped {
                condition.unlock()
                return
            }
            var batch = subscriber.chunks
            subscriber.chunks.removeAll()
            // `queuedBytes` tracks waiting chunks only. Keep the detached
            // batch bounded separately so live output can queue while replay
            // is being emitted without falsely overflowing at the 64 KiB
            // replay boundary.
            subscriber.queuedBytes = 0
            // Older subscribers fail closed on unknown stream ops: frame the
            // replay only for clients that opted in via subscribe features.
            if subscriber.primed == false, subscriber.replayBatches {
                let replayCount = batch.prefix { notice in
                    if case .replay = notice { return true }
                    return false
                }.count
                let byteCount = batch.prefix(replayCount).reduce(0) { total, notice in
                    if case .replay(_, let bytes) = notice { return total + bytes.count }
                    return total
                }
                batch.insert(
                    .replayBegin(
                        batch: subscriber.replayBatch,
                        truncated: subscriber.replayTruncated,
                        byteCount: byteCount
                    ),
                    at: 0
                )
                batch.insert(.replayEnd(batch: subscriber.replayBatch), at: replayCount + 1)
            }
            subscriber.primed = true
            let dropped = subscriber.dropped
            flushing.insert(subscriber.id)
            // The queue is empty again: a PTY read waiting for room goes on.
            condition.broadcast()
            condition.unlock()
            var ended = false
            var sendFailed = false
            for notice in batch {
                if subscriber.emit(notice) == false {
                    sendFailed = true
                    if case .overflow = notice {
                        break
                    }
                    _ = subscriber.emit(.overflow)
                    break
                }
                if case .exited = notice { ended = true }
            }
            condition.lock()
            flushing.remove(subscriber.id)
            condition.broadcast()
            if sendFailed {
                subscriber.dropped = true
                subscriber.stopped = true
                subscriber.chunks.removeAll()
                subscriber.queuedBytes = 0
                subscribers[subscriber.id] = nil
                if inputOwner == subscriber.id {
                    inputOwner = nil
                    enqueueOwnerLocked(false)
                }
                condition.unlock()
                return
            }
            if dropped || ended {
                // The overflow/exit notice is already on the wire. Remove the
                // subscriber so the same client id can subscribe again and
                // resume from replay; acquire fails closed until it does.
                subscriber.stopped = true
                subscriber.chunks.removeAll()
                subscriber.queuedBytes = 0
                subscribers[subscriber.id] = nil
                if inputOwner == subscriber.id {
                    inputOwner = nil
                    enqueueOwnerLocked(false)
                }
                condition.unlock()
                return
            }
            condition.unlock()
        }
    }

    private func writeAll(fd: Int32, bytes: Data) -> TerminalWriteOutcome {
        let raw = [UInt8](bytes)
        var offset = 0
        while offset < raw.count {
            let count = raw.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
            }
            if count > 0 {
                offset += count
                continue
            }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                var state = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&state, 1, 200)
                if ready < 0, errno == EINTR { continue }
                if ready > 0, (state.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                    return terminalWriteOutcome(written: offset, hardFailure: true)
                }
                continue
            }
            return terminalWriteOutcome(written: offset, hardFailure: true)
        }
        return .flushed
    }

    /// Output bytes are not translated. `ISIG` still turns VINTR into SIGINT
    /// for the foreground process group. Applications can enable cooked mode.
    private static func configureSlave(_ fd: Int32) -> Bool {
        var term = termios()
        guard tcgetattr(fd, &term) == 0 else { return false }
        cfmakeraw(&term)
        term.c_lflag |= tcflag_t(ISIG)
        setControlCharacter(&term, VINTR, 3)
        setControlCharacter(&term, VQUIT, 28)
        setControlCharacter(&term, VSUSP, 26)
        return tcsetattr(fd, TCSANOW, &term) == 0
    }

    private func trimUnprimed(_ subscriber: Subscriber) {
        let limit = TerminalStreamLimits.subscriberQueueBytes
        while subscriber.queuedBytes > limit {
            guard let index = subscriber.chunks.firstIndex(where: { notice in
                switch notice {
                case .output, .replay:
                    return true
                case .inputOwner, .window, .exited, .overflow, .replayBegin, .replayEnd:
                    return false
                }
            }) else {
                return
            }
            switch subscriber.chunks.remove(at: index) {
            case .output(_, let bytes), .replay(_, let bytes):
                subscriber.queuedBytes -= bytes.count
                subscriber.replayTruncated = true
            case .inputOwner, .window, .exited, .overflow, .replayBegin, .replayEnd:
                break
            }
        }
    }

    private static func setControlCharacter(_ term: inout termios, _ index: Int32, _ value: UInt8) {
        withUnsafeMutableBytes(of: &term.c_cc) { raw in
            let offset = Int(index)
            guard offset >= 0, offset < raw.count else { return }
            raw[offset] = value
        }
    }

    private static func applyWindow(rows: Int, columns: Int, fd: Int32) -> Bool {
        var size = winsize()
        size.ws_row = UInt16(rows)
        size.ws_col = UInt16(columns)
        size.ws_xpixel = 0
        size.ws_ypixel = 0
        return ioctl(fd, TIOCSWINSZ, &size) == 0
    }

    private static func setNonblocking(_ fd: Int32) -> Bool {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0 else { return false }
        return fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0
    }

}

/// Exit axis of a `RuntimeTerminal`. Only `finish` writes it.
private enum ExitPhase: Equatable {
    case running
    /// `finish` ran: facts report exited and input is refused; the drain and
    /// the exit notice are still pending.
    case draining(status: Int32?)
    /// The exit notice was queued; late attaches get `.exited(status ?? -1)`.
    case delivered(status: Int32?)

    var hasFinished: Bool { self != .running }

    var isDelivered: Bool {
        if case .delivered = self { return true }
        return false
    }
}

/// Reader-thread axis of a `RuntimeTerminal`.
private enum ReaderPhase: Equatable {
    case notStarted
    case running
    case stopped
}

/// Master-descriptor axis of a `RuntimeTerminal`. The descriptors themselves
/// stay separate vars and are closed together on `.closed`.
private enum MasterPhase: Equatable {
    case open
    case shuttingDown
    case closed
}

// Confined to `RuntimeTerminal.condition`: only touched while the owner holds
// its condition lock. Never shared directly.
private final class Subscriber: @unchecked Sendable {
    let id: UUID
    let emit: @Sendable (TerminalNotice) -> Bool
    let windowNotices: Bool
    let replayBatches: Bool
    var chunks: [TerminalNotice] = []
    var queuedBytes = 0
    var replayBatch = UUID()
    var replayTruncated = false
    var deliver = false
    var primed = false
    var dropped = false
    var stopped = false

    init(id: UUID, emit: @escaping @Sendable (TerminalNotice) -> Bool, windowNotices: Bool = false, replayBatches: Bool = true) {
        self.id = id
        self.emit = emit
        self.windowNotices = windowNotices
        self.replayBatches = replayBatches
    }
}
#endif
