#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import RVIsolation

guard let restorer = LocalTerminalRestorer.engage(STDIN_FILENO) else {
    FileHandle.standardError.write(Data("probe: stdin is not a terminal\n".utf8))
    exit(2)
}
// engage() arms SIGINT. Dropping the restorer here disarms that handler,
// and raise then dies as an uncaught SIGINT instead of exiting 1.
_ = withExtendedLifetime(restorer) {
    raise(SIGINT)
}
exit(3)
#else
import Foundation
exit(0)
#endif
