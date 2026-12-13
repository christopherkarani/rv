import Foundation
import RVDomain
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// rv's memory of the agents it wired (lost-hook memory): `rv setup`
/// records each agent it wires, and uninstalling or unwiring an agent
/// forgets it. Doctor and rvd's keeper read it, so an agent whose hook
/// vanished along with its settings reads as "lost rv's hook", not as an
/// agent rv never set up.
///
/// One small owner-only file, `wired-agents` in rv's config dir: a JSON
/// array of agent names, written 0600 through a temporary file and a
/// rename, never through a link. An unreadable file reads as empty: it can
/// only ever add a finding, never hide one rv would otherwise show.
public struct WiredAgentsRecord: Equatable, Sendable {
    public static let fileName = "wired-agents"
    static let maxFileBytes = 4096

    public let configDirectory: URL

    public init(configDirectory: URL) {
        self.configDirectory = configDirectory
    }

    public var file: URL { configDirectory.appendingPathComponent(Self.fileName, isDirectory: false) }

    /// The agents rv remembers wiring.
    public func read() -> Set<HookHost> {
        // unsafe: open gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`info`) that outlive the call; buffer pointers are used only inside their closure, with the
        // buffer's own count.
        let fd = unsafe open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var info = stat()
        guard unsafe fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
              info.st_size > 0, info.st_size <= Self.maxFileBytes
        else { return [] }
        var buffer = [UInt8](repeating: 0, count: Self.maxFileBytes)
        let count = buffer.withUnsafeMutableBytes { unsafe posixRead(fd, $0.baseAddress, Self.maxFileBytes) }
        guard count > 0,
              let names = try? JSONDecoder().decode([String].self, from: Data(buffer[0..<count]))
        else { return [] }
        return Set(names.compactMap(HookHost.init(rawValue:)))
    }

    /// Adds `hosts` to the memory.
    public func remember(_ hosts: Set<HookHost>) throws {
        guard hosts.isEmpty == false else { return }
        let current = read()
        guard hosts.isSubset(of: current) == false else { return }
        try write(current.union(hosts))
    }

    /// Removes `hosts` from the memory; the file goes when none is left.
    public func forget(_ hosts: Set<HookHost>) throws {
        let current = read()
        guard current.isDisjoint(with: hosts) == false else { return }
        let left = current.subtracting(hosts)
        if left.isEmpty {
            // unsafe: unlink gets String arguments as C strings that live for the call.
            unsafe unlink(file.path)
        } else {
            try write(left)
        }
    }

    /// Forgets every agent (`rv uninstall`).
    public func forgetAll() {
        // unsafe: unlink gets String arguments as C strings that live for the call.
        unsafe unlink(file.path)
    }

    private func write(_ hosts: Set<HookHost>) throws {
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let names = HookHost.setupSlotOrder.filter(hosts.contains).map(\.rawValue)
        let data = try JSONEncoder().encode(names) + Data("\n".utf8)
        let temporary = configDirectory.appendingPathComponent(".\(Self.fileName).\(getpid())")
        // unsafe: open, rename, unlink get String arguments as C strings that live for the call; buffer
        // pointers are used only inside their closure, with the buffer's own count.
        unsafe unlink(temporary.path)
        let fd = unsafe open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let wrote = unsafe data.withUnsafeBytes { unsafe posixWrite(fd, $0.baseAddress, $0.count) }
        let mode = fchmod(fd, 0o600)
        close(fd)
        guard wrote == data.count, mode == 0, unsafe rename(temporary.path, file.path) == 0 else {
            unsafe unlink(temporary.path)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

private func posixRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    // unsafe: thin read(2) wrapper; callers pass a buffer of at least `count` bytes that lives for the call.
    unsafe read(fd, buffer, count)
}

private func posixWrite(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
    // unsafe: thin write(2) wrapper; callers pass a buffer of at least `count` bytes that lives for the call.
    unsafe write(fd, buffer, count)
}
