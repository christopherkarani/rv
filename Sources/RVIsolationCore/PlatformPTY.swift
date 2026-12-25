#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import CRVLinux
import Glibc
#endif

/// A pseudo-terminal's steps, one call each on both systems. The main end
/// stays with rv; a child opens the other end by its name.
package enum PlatformPTY {
    /// The main end: close-on-exec, and nobody's controlling terminal.
    /// Below 0 when there is none, with `errno`.
    package static func open() -> Int32 {
        #if canImport(Darwin)
        posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC)
        #else
        rv_linux_terminal_open()
        #endif
    }

    package static func grant(_ mainEnd: Int32) -> Bool {
        #if canImport(Darwin)
        grantpt(mainEnd) == 0
        #else
        rv_linux_terminal_grant(mainEnd) == 0
        #endif
    }

    package static func unlock(_ mainEnd: Int32) -> Bool {
        #if canImport(Darwin)
        unlockpt(mainEnd) == 0
        #else
        rv_linux_terminal_unlock(mainEnd) == 0
        #endif
    }

    /// The path of the other end, nil when `mainEnd` is not a terminal's.
    package static func otherEnd(_ mainEnd: Int32) -> String? {
        var name = [CChar](repeating: 0, count: Int(PATH_MAX))
        #if canImport(Darwin)
        let status = ptsname_r(mainEnd, &name, name.count)
        #else
        let status = rv_linux_terminal_name(mainEnd, &name, name.count)
        #endif
        guard status == 0, let end = name.firstIndex(of: 0) else { return nil }
        return String(decoding: name[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
