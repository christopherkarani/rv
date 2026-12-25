#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import Synchronization

extension Thread {
    /// Runs the proxy's blocking work on a thread of its own. GCD's pool adds
    /// about one thread a second once its threads block, so work waiting on
    /// sockets there stalls every other connection.
    static func startEgress(_ work: @escaping @Sendable () -> Void) {
        let thread = Thread(block: work)
        thread.qualityOfService = .userInitiated
        // macOS's own size for a second thread. Linux's 8 MB makes starting
        // one several times dearer, as glibc can keep few of that size for reuse.
        thread.stackSize = 512 * 1024
        thread.start()
    }
}

/// The hard cap on connections one proxy holds. Each costs up to two
/// descriptors and two threads (three while a name resolves).
final class EgressConnectionSlots: Sendable {
    static let maximumConnections = 256
    static let maximumRefusals = 16

    private let held: Mutex<EgressSlotCount>

    init(limit: Int = EgressConnectionSlots.limit(openFiles: openFileLimit()), refusalLimit: Int = maximumRefusals) {
        held = Mutex(EgressSlotCount(limit: limit, refusalLimit: refusalLimit))
    }

    /// One proxy takes at most half the process's descriptors, two per
    /// connection: the supervisor that runs it needs others. macOS starts a
    /// process with 256.
    static func limit(openFiles: Int) -> Int {
        min(maximumConnections, max(1, openFiles / 4))
    }

    private static func openFileLimit() -> Int {
        var limits = rlimit()
        #if canImport(Darwin)
        let read = getrlimit(RLIMIT_NOFILE, &limits)
        #else
        let read = getrlimit(__rlimit_resource_t(RLIMIT_NOFILE.rawValue), &limits)
        #endif
        return read == 0 ? Int(clamping: limits.rlim_cur) : 256
    }

    func take() -> EgressSlot { held.withLock { $0.take() } }

    func give(_ slot: EgressSlot) { held.withLock { $0.give(slot) } }

    /// Connections being served or refused right now.
    var inUse: Int { held.withLock { $0.service + $0.refusal } }
}

/// What one accepted connection may have.
enum EgressSlot: Sendable, Equatable {
    /// Served in full.
    case service
    /// Past the cap: its request is read and answered, never dialed.
    case refusal
    /// Past the refusals too: answered unread and closed at once. Holds nothing.
    case none
}

struct EgressSlotCount: Sendable, Equatable {
    let limit: Int
    let refusalLimit: Int
    private(set) var service = 0
    private(set) var refusal = 0

    init(limit: Int, refusalLimit: Int) {
        self.limit = limit
        self.refusalLimit = refusalLimit
    }

    mutating func take() -> EgressSlot {
        if service < limit {
            service += 1
            return .service
        }
        guard refusal < refusalLimit else { return .none }
        refusal += 1
        return .refusal
    }

    mutating func give(_ slot: EgressSlot) {
        switch slot {
        case .service: service -= 1
        case .refusal: refusal -= 1
        case .none: break
        }
    }
}

/// Caps how many host lookups may be outstanding at once. A lookup that
/// outlives the proxy's deadline still holds its slot until `getaddrinfo`
/// returns. A request that finds the budget spent waits for a slot inside
/// its own resolve deadline, then denies `dns-failed` without resolving.
/// Each proxy owns a `perProxyLimit` budget whose `parent` is
/// `processCeiling`, so a runtime that hangs its own lookups exhausts only
/// its own slots while total blocked threads stay bounded.
final class EgressResolverBudget: Sendable {
    static let perProxyLimit = 32
    static let processCeiling = EgressResolverBudget(limit: 128)

    let limit: Int
    /// Also charged on every acquire; nil for a root budget.
    let parent: EgressResolverBudget?
    private let free: DispatchSemaphore

    init(limit: Int, parent: EgressResolverBudget? = nil) {
        self.limit = limit
        self.parent = parent
        // Counted up from zero: libdispatch traps when a semaphore is freed
        // below the value it was created with, and a hung lookup holds a slot.
        free = DispatchSemaphore(value: 0)
        for _ in 0..<limit { free.signal() }
    }

    /// Takes a slot, waiting for one until `deadline`; without a deadline it does not wait.
    func acquire(until deadline: DispatchTime = .now()) -> Bool {
        guard free.wait(timeout: deadline) == .success else { return false }
        guard parent?.acquire(until: deadline) ?? true else {
            free.signal()
            return false
        }
        return true
    }

    func release() {
        free.signal()
        parent?.release()
    }
}
