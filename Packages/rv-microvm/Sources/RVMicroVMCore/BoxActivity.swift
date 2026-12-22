import Synchronization

/// When anything last happened in one box, as the Mac side sees it: a key,
/// paste, resize or signal from a run, output from an agent, or bytes on
/// any of its ports. The holder rests a box that stays quiet
/// (``BoxRest``); while it rests, the first touch wakes it.
///
/// `touch` is one atomic store, cheap enough for every read on a bridge.
public final class BoxActivity: Sendable {
    private let origin = ContinuousClock.now
    private let lastMillis = Atomic<Int64>(0)
    /// Set while the box rests or is about to: the next touch wakes it.
    private let armed = Atomic<Bool>(false)
    private let onWake = Mutex<(@Sendable () -> Void)?>(nil)

    public init() {}

    /// Seconds since this box's holder started.
    public var now: Double { Self.seconds(ContinuousClock.now - origin) }

    /// The last touch, on the same clock as ``now``.
    public var last: Double { Double(lastMillis.load(ordering: .acquiring)) / 1000 }

    public func touch() {
        lastMillis.store(Int64(now * 1000), ordering: .releasing)
        guard armed.load(ordering: .acquiring), armed.exchange(false, ordering: .acquiringAndReleasing) else { return }
        onWake.withLock { $0 }?()
    }

    /// Where a touch while armed goes (the holder's wake).
    public func onWake(_ wake: @escaping @Sendable () -> Void) {
        onWake.withLock { $0 = wake }
    }

    /// The next touch calls the wake handler once.
    public func arm() { armed.store(true, ordering: .releasing) }

    public func disarm() { armed.store(false, ordering: .releasing) }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
