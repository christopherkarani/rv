#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import CDispatch // The compiler looks for `pthread_attr_t.init` here.
import Glibc
#endif
import Foundation

/// Runs the proxy's blocking work on a thread of its own. GCD's pool adds
/// about one thread a second once its threads block, so work waiting on
/// sockets there stalls every other connection.
enum EgressThread {
    typealias Starter = @Sendable (@escaping @Sendable () -> Void) -> Bool

    /// False when the system has no thread to give; `work` then never runs,
    /// and the caller gives back what it held for it. `Foundation.Thread`
    /// does not report that, which is why this calls `pthread_create`.
    static func start(_ work: @escaping @Sendable () -> Void) -> Bool {
        var attributes = pthread_attr_t()
        guard pthread_attr_init(&attributes) == 0 else { return false }
        defer { pthread_attr_destroy(&attributes) }
        // macOS's own size for a second thread. Linux's 8 MB makes starting
        // one several times dearer, as glibc can keep few of that size for reuse.
        pthread_attr_setstacksize(&attributes, 512 * 1024)
        pthread_attr_setdetachstate(&attributes, Int32(PTHREAD_CREATE_DETACHED))
        let box = Unmanaged.passRetained(Work(work))
        #if canImport(Darwin)
        pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_USER_INITIATED, 0)
        var thread: pthread_t?
        let result = pthread_create(&thread, &attributes, { context in
            let work = Unmanaged<Work>.fromOpaque(context).takeRetainedValue()
            autoreleasepool { work.run() }
            return nil
        }, box.toOpaque())
        #else
        var thread = pthread_t()
        let result = pthread_create(&thread, &attributes, { context in
            guard let context else { return nil }
            Unmanaged<Work>.fromOpaque(context).takeRetainedValue().run()
            return nil
        }, box.toOpaque())
        #endif
        if result != 0 { box.release() }
        return result == 0
    }

    private final class Work: Sendable {
        let run: @Sendable () -> Void

        init(_ run: @escaping @Sendable () -> Void) {
            self.run = run
        }
    }
}
