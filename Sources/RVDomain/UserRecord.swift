#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One account from the user database (passwd).
///
/// Read through getpwnam_r / getpwuid_r, never getpwnam / getpwuid: those
/// return libc's one static record, so two lookups at once (rvd serves
/// requests concurrently) could read each other's account.
public struct UserRecord: Sendable, Equatable {
    public let uid: UInt32
    /// The login name; empty when the record has none.
    public let name: String
    public let home: String
    /// The full-name (gecos) field, when present and valid UTF-8.
    public let gecos: String?

    /// The account called `name`; nil when there is none or the lookup fails.
    public init?(named name: String) {
        // unsafe: lookUp hands the call pointers to its own locals (see there);
        // `name` passes as a C string that lives for the call.
        guard let record = unsafe Self.lookUp({ entry, buffer, count, found in
            unsafe getpwnam_r(name, entry, buffer, count, found)
        }) else { return nil }
        self = record
    }

    /// The account with `uid`; nil when there is none or the lookup fails.
    public init?(uid: UInt32) {
        // unsafe: lookUp hands the call pointers to its own locals (see there).
        guard let record = unsafe Self.lookUp({ entry, buffer, count, found in
            unsafe getpwuid_r(uid_t(uid), entry, buffer, count, found)
        }) else { return nil }
        self = record
    }

    private init(uid: UInt32, name: String, home: String, gecos: String?) {
        self.uid = uid
        self.name = name
        self.home = home
        self.gecos = gecos
    }

    /// Runs a reentrant passwd lookup with a local record and buffer,
    /// doubling the buffer on ERANGE up to 1 MiB.
    // unsafe: the lookup fills the local `entry`, whose strings point into
    // `buffer`. pw_dir, pw_name and pw_gecos are copied into Strings inside
    // the buffer's closure, while `buffer` is alive; no pointer escapes it.
    private static func lookUp(
        _ call: (UnsafeMutablePointer<passwd>, UnsafeMutablePointer<CChar>, Int,
                 UnsafeMutablePointer<UnsafeMutablePointer<passwd>?>) -> Int32
    ) -> UserRecord? {
        var size = 4_096
        while size <= 1 << 20 {
            // unsafe: the lookup fills the local `entry`, whose strings point into `buffer`; its strings are
            // copied inside the buffer's closure.
            var entry = unsafe passwd()
            var found: UnsafeMutablePointer<passwd>?
            var buffer = [CChar](repeating: 0, count: size)
            let record: UserRecord?? = buffer.withUnsafeMutableBufferPointer { storage in
                guard let base = storage.baseAddress else { return .some(nil) }
                let code = unsafe call(&entry, base, storage.count, &found)
                if code == ERANGE { return .none }
                guard code == 0, unsafe found != nil, let dir = unsafe entry.pw_dir else { return .some(nil) }
                let name = unsafe entry.pw_name.map { unsafe String(cString: $0) } ?? ""
                let gecos = unsafe entry.pw_gecos.flatMap { unsafe String(validatingCString: $0) }
                return .some(UserRecord(
                    uid: UInt32(unsafe entry.pw_uid), name: name, home: unsafe String(cString: dir), gecos: gecos))
            }
            if let record { return record }
            size *= 2
        }
        return nil
    }
}
