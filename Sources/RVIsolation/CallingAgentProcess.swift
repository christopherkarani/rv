#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import RVIsolationCore

/// Whether an agent's own program is among the processes above this one.
/// The environment marks an agent sets (`AgentHostMarkers`) are gone after
/// `env -i`; the process above is not. `rv run` asks both before it gives a
/// command real values.
///
/// Not a wall: a command an agent hands to something else to start (a new
/// Terminal window, launchd) has no agent above it.
package enum CallingAgentProcess {
    /// Program names that are an agent, whole.
    static let programs: Set<String> = [
        "claude", "codex", "opencode", "gemini", "cursor-agent", "grok", "agy", "antigravity", "hermes", "openclaw", "copilot",
        "muse", "droid", "amp", "aider", "goose", "crush", "cline",
    ]
    /// Where an agent's program has another name: Claude Code runs as
    /// `~/.local/share/claude/versions/2.1.354`.
    static let places = ["/claude/versions/", "/Claude.app/", "/Codex.app/", "/@anthropic-ai/", "/@openai/codex"]

    static func isAgent(_ path: String) -> Bool {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        let plain = name.hasSuffix(" (deleted)") ? String(name.dropLast(10)) : name
        return programs.contains(plain) || places.contains { path.contains($0) }
    }

    /// True when one is above, or when the way up could not be read.
    package static func isAbove(_ pid: Int32 = getpid()) -> Bool {
        isAbove(pid, parent: parent(of:), program: program(of:))
    }

    static func isAbove(_ pid: Int32, parent: (Int32) -> Int32?, program: (Int32) -> [String]) -> Bool {
        var current = pid
        for _ in 0..<64 {
            guard let above = parent(current) else { return true }
            if above <= 1 { return false }
            if program(above).contains(where: isAgent) { return true }
            current = above
        }
        return true
    }

    #if canImport(Darwin)
    /// From `sysctl`, which answers for root's processes too: Terminal
    /// starts a shell under root's `login`, and libproc's lookup would not
    /// read past it.
    static func parent(of pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    /// The file it runs, and for a script run by node, bun or python the
    /// script too.
    static func program(of pid: Int32) -> [String] {
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return [] }
        let path = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return [path] + script(path, arguments: arguments(of: pid))
    }

    /// `KERN_PROCARGS2`: a count, the path, padding, then the arguments.
    private static func arguments(of pid: Int32) -> [String] {
        var name = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 4, size <= 1_048_576 else { return [] }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return [] }
        let rest = bytes[4..<size]
        guard let end = rest.firstIndex(of: 0), let start = rest[end...].firstIndex(where: { $0 != 0 }) else { return [] }
        return rest[start...].split(separator: 0, maxSplits: 8).prefix(8).map { String(decoding: $0, as: UTF8.self) }
    }
    #else
    static func parent(of pid: Int32) -> Int32? {
        guard case .found(let process) = HostProcessTable.make().lookup(pid) else { return nil }
        return Int32(bitPattern: process.parent)
    }

    static func program(of pid: Int32) -> [String] {
        guard case .file(let path, _)? = HostProcessTable.make().executable(pid) else { return [] }
        var arguments: [String] = []
        if case .value(let bytes) = ProcFSReader.file("/proc/\(pid)/cmdline") {
            arguments = bytes.split(separator: 0, maxSplits: 8).prefix(8).map { String(decoding: $0, as: UTF8.self) }
        }
        return [path] + script(path, arguments: arguments)
    }
    #endif

    private static let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3"]

    /// The script an interpreter runs: its first argument that is not an
    /// option.
    static func script(_ path: String, arguments: [String]) -> [String] {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        guard interpreters.contains(name) || name.hasPrefix("python3.") else { return [] }
        return arguments.dropFirst().first { $0.hasPrefix("-") == false }.map { [$0] } ?? []
    }
}
