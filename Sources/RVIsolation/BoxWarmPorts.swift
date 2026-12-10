#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The Mac ports the project's warm VM relays to (plan piece 1.6, fast
/// warm start). The VM's relays to rv's egress proxy, secret gateway and
/// MCP bridge are fixed when it boots; each run of rv used to bind fresh
/// ports, so the holder had to stop the VM and boot it again every time.
/// A run now tries the ports the last run used first, and when it gets
/// all of them the holder hands it the VM that is still running
/// (``BoxWarmHolder``), with no boot.
///
/// Only a preference: a port another process holds is never taken from it
/// (each listener binds as usual and falls back to a fresh port), and a
/// run with other ports gets a fresh VM, as before. While no session runs
/// the holder keeps the VM's relays shut, so a port that changed hands in
/// between is never reached from the box.
package struct BoxWarmPorts: Codable, Equatable, Sendable {
    package var egress: Int?
    package var gateway: Int?
    package var mcp: Int?

    package init(egress: Int? = nil, gateway: Int? = nil, mcp: Int? = nil) {
        self.egress = egress
        self.gateway = gateway
        self.mcp = mcp
    }

    static let fileName = "warm-ports.json"

    package static func path(layout: BoxProjectVMLayout) -> String { "\(layout.directory)/\(fileName)" }

    /// Unprivileged and not the ephemeral wildcard: a recorded 0 or a low
    /// port is never asked for.
    package static func isUsable(_ port: Int) -> Bool { (1024...65_535).contains(port) }

    /// Unusable entries dropped; nil when nothing usable is left.
    package var sanitized: BoxWarmPorts? {
        let kept = BoxWarmPorts(
            egress: egress.flatMap { Self.isUsable($0) ? $0 : nil },
            gateway: gateway.flatMap { Self.isUsable($0) ? $0 : nil },
            mcp: mcp.flatMap { Self.isUsable($0) ? $0 : nil })
        return kept == BoxWarmPorts() ? nil : kept
    }

    package static func decode(_ data: Data) -> BoxWarmPorts? {
        guard data.count <= 4096 else { return nil }
        return (try? JSONDecoder().decode(BoxWarmPorts.self, from: data))?.sanitized
    }

    package func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(self)
    }

    /// The ports the last run recorded, or nil (none, unreadable, a link).
    package static func read(layout: BoxProjectVMLayout) -> BoxWarmPorts? {
        let fd = open(path(layout: layout), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: 4097)
        let count = bytes.withUnsafeMutableBytes { warmPortsRead(fd, $0.baseAddress, $0.count) }
        guard count > 0 else { return nil }
        return decode(Data(bytes.prefix(count)))
    }

    /// Records this run's ports beside the VM's disks (owner-only). Never
    /// fails a launch: without the record the next run boots afresh.
    package static func write(_ ports: BoxWarmPorts, layout: BoxProjectVMLayout) {
        guard let data = ports.sanitized?.encoded() else { return }
        let target = path(layout: layout)
        let temporary = target + ".\(getpid()).tmp"
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let written = data.withUnsafeBytes { warmPortsWrite(fd, $0.baseAddress, $0.count) }
        let closed = close(fd) == 0
        guard written == data.count, closed, rename(temporary, target) == 0 else {
            unlink(temporary)
            return
        }
    }
}

/// `read(2)` and `write(2)`, named apart from `BoxWarmPorts.read` and `.write`.
private func warmPortsRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    read(fd, buffer, count)
}

private func warmPortsWrite(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
    write(fd, buffer, count)
}
