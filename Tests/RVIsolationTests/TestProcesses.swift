#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import RVIsolationCore

/// The path of the program `pid` runs, as the kernel gives it.
func programPath(_ pid: pid_t) -> String? {
    switch HostProcessTable.make().executable(pid) {
    case .path(let path), .file(let path, _): path
    case nil: nil
    }
}
#endif
