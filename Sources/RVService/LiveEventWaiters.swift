/// `LiveEventBus`'s waiting readers as a pure value. A wait is armed under
/// the bus lock, then parks its continuation (`Resume`) in a second lock
/// turn, so a publish, timeout or cancel can land in between: it marks the
/// wait fired and the park resumes at once instead of sleeping through it.
///
/// Every method hands back what to resume; the bus resumes it outside the
/// lock. `LiveEventWaiterLawTests` drives it with plain values.
struct LiveEventWaiters<ID: Hashable & Sendable, Resume: Sendable>: Sendable {
    enum Phase: Sendable {
        /// Registered; the continuation is not installed yet.
        case armed
        case waiting(Resume)
        /// Woken (publish, timeout or cancel) before it started waiting.
        case fired
    }

    struct Waiter: Sendable {
        var phase: Phase
        /// Counts against the bus's wire cap.
        let wire: Bool
    }

    private(set) var waiters: [ID: Waiter] = [:]

    /// Wire polls registered now.
    var wireCount: Int { waiters.values.filter(\.wire).count }

    /// Registers a wait. False for a wire wait past `maxWire`: the caller
    /// answers at once.
    mutating func arm(_ id: ID, wire: Bool, maxWire: Int) -> Bool {
        if wire, wireCount >= maxWire { return false }
        waiters[id] = Waiter(phase: .armed, wire: wire)
        return true
    }

    /// Installs `resume` for an armed wait. True when it must resume at
    /// once: already fired, or never armed.
    mutating func park(_ id: ID, _ resume: Resume) -> Bool {
        guard let waiter = waiters[id] else { return true }
        if case .armed = waiter.phase {
            waiters[id]?.phase = .waiting(resume)
            return false
        }
        waiters[id] = nil
        return true
    }

    /// A publish: every parked wait is handed back and removed; every
    /// armed one is marked fired.
    mutating func fireAll() -> [Resume] {
        var woken: [Resume] = []
        for (id, waiter) in waiters {
            switch waiter.phase {
            case .waiting(let resume):
                woken.append(resume)
                waiters[id] = nil
            case .armed:
                waiters[id]?.phase = .fired
            case .fired:
                break
            }
        }
        return woken
    }

    /// Ends one wait (timeout or cancel): hands it back if parked, marks it
    /// fired if not parked yet.
    mutating func wake(_ id: ID) -> Resume? {
        guard let waiter = waiters[id] else { return nil }
        switch waiter.phase {
        case .waiting(let resume):
            waiters[id] = nil
            return resume
        case .armed:
            waiters[id]?.phase = .fired
            return nil
        case .fired:
            return nil
        }
    }

    /// The wait is over; forget it.
    mutating func drop(_ id: ID) {
        waiters[id] = nil
    }
}
