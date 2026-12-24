#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import Synchronization

/// The signals sent to this process, as a stream, in place of what they
/// would do to it. Lasts as long as the process: the holder and a run
/// listen until they exit.
///
/// macOS hears each through a dispatch source. libdispatch's Linux source
/// hears only a signal every thread blocks, so there a handler writes the
/// number to a pipe that one thread reads.
enum HostSignals {
    static func stream(_ numbers: [Int32]) -> AsyncStream<Int32>? {
        let (stream, continuation) = AsyncStream.makeStream(of: Int32.self, bufferingPolicy: .unbounded)
        #if canImport(Darwin)
        let sources = numbers.map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { continuation.yield(number) }
            source.resume()
            return source
        }
        kept.withLock { $0 += sources }
        return stream
        #else
        guard relayStarted else { return nil }
        listeners.withLock { $0.append((Set(numbers), continuation)) }
        for number in numbers { signal(number, hostSignalHandler) }
        return stream
        #endif
    }

    #if canImport(Darwin)
    private static let kept = Mutex<[any DispatchSourceSignal]>([])
    #else
    /// The pipe's write end, or -1 before it exists. Read by the handler.
    fileprivate static let writeEnd = Atomic<Int32>(-1)
    private static let listeners = Mutex<[(numbers: Set<Int32>, to: AsyncStream<Int32>.Continuation)]>([])
    private static let relayStarted: Bool = startRelay()

    private static func startRelay() -> Bool {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return false }
        let (reading, writing) = (ends[0], ends[1])
        // Never inherited. A full pipe drops a signal instead of blocking its handler.
        guard fcntl(reading, F_SETFD, FD_CLOEXEC) == 0, fcntl(writing, F_SETFD, FD_CLOEXEC) == 0,
            fcntl(writing, F_SETFL, O_NONBLOCK) == 0
        else {
            HostSocket.close(reading)
            HostSocket.close(writing)
            return false
        }
        Thread.detachNewThread {
            // One thread takes them whatever mask the process started with.
            var every = sigset_t()
            sigfillset(&every)
            _ = pthread_sigmask(SIG_UNBLOCK, &every, nil)
            var numbers = [UInt8](repeating: 0, count: 64)
            while true {
                let count = read(reading, &numbers, numbers.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return }
                let current = listeners.withLock { $0 }
                for number in numbers.prefix(count).map(Int32.init) {
                    for listener in current where listener.numbers.contains(number) { listener.to.yield(number) }
                }
            }
        }
        writeEnd.store(writing, ordering: .sequentiallyConsistent)
        return true
    }
    #endif
}

#if !canImport(Darwin)
/// Async-signal-safe: an atomic load, one `write`, `errno` put back.
private func hostSignalHandler(_ number: Int32) {
    let saved = errno
    let descriptor = HostSignals.writeEnd.load(ordering: .sequentiallyConsistent)
    if descriptor >= 0 {
        var byte = UInt8(truncatingIfNeeded: number)
        _ = write(descriptor, &byte, 1)
    }
    errno = saved
}
#endif
