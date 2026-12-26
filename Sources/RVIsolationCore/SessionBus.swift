#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Where this person's desktop session listens on Linux (D-Bus), for the few
/// system tools rv runs that need it.
package enum SessionBus {
    /// Where systemd keeps each account's own runtime folder.
    package static let userRuntimeRoot = "/run/user"

    /// The variables that name it: the uid's own `/run/user/<uid>/bus` when
    /// that is a socket this uid owns, only without it what `environment`
    /// says. Nil with neither: a tool must never start a bus of its own.
    package static func variables(
        in environment: [String: String], uid: UInt32, isOwnedSocket: (String, UInt32) -> Bool = isOwnedSocket
    ) -> [String: String]? {
        let runtime = "\(userRuntimeRoot)/\(uid)"
        if isOwnedSocket("\(runtime)/bus", uid) {
            return ["DBUS_SESSION_BUS_ADDRESS": "unix:path=\(runtime)/bus", "XDG_RUNTIME_DIR": runtime]
        }
        guard let address = environment["DBUS_SESSION_BUS_ADDRESS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), address.isEmpty == false,
            address.contains("\n") == false
        else { return nil }
        var variables = ["DBUS_SESSION_BUS_ADDRESS": address]
        if let runtime = environment["XDG_RUNTIME_DIR"], runtime.isEmpty == false { variables["XDG_RUNTIME_DIR"] = runtime }
        return variables
    }

    /// True when `path` is a socket owned by `uid`. A link is not followed.
    package static func isOwnedSocket(_ path: String, _ uid: UInt32) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFSOCK && UInt32(info.st_uid) == uid
    }
}
