#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `proc_listchildpids` and `proc_listpgrppids` return a pid count, not
/// bytes like `proc_listpids`. A full buffer gives no other sign that pids
/// were left out, so it is asked again with a larger one.
package func listedPIDs(
    _ call: (pid_t, UnsafeMutableRawPointer?, Int32) -> Int32,
    _ pid: pid_t
) -> [pid_t] {
    var capacity = 512
    while true {
        var buffer = [Int32](repeating: 0, count: capacity)
        let listed = buffer.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return -1 }
            return call(pid, base, Int32(raw.count))
        }
        guard listed > 0 else { return [] }
        // Far past any pid limit: take what fits instead of asking forever.
        if Int(listed) >= capacity, capacity < 1 << 20 {
            capacity *= 2
            continue
        }
        return buffer.prefix(min(Int(listed), capacity)).compactMap { value in
            value > 1 ? pid_t(value) : nil
        }
    }
}
