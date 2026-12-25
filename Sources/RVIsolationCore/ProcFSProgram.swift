#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// What a process of this user runs, for finding rv's own programs.
package struct ProcFSProgram: Equatable, Sendable {
    /// The file it runs, by the name it started under. Nil when the kernel
    /// would not say (a program that runs as someone else too).
    package var path: String?
    /// Its own words for what it was started with; it can change them, or
    /// leave none.
    package var arguments: [String]
    /// When it started, in seconds since 1970. Nil when unread.
    package var startedAt: UInt64?
}

extension ProcFSProcessTable {
    /// Nil when `pid` is gone, became another process meanwhile, or says
    /// nothing about itself.
    package func program(_ pid: pid_t) -> ProcFSProgram? {
        guard case .found(let before) = lookup(pid),
            case .value(let line) = ProcFSReader.file("\(root)/\(pid)/cmdline")
        else { return nil }
        var program = ProcFSProgram(arguments: ProcFSParse.arguments(commandLine: line))
        if case .value(let boot) = ProcFSReader.file("\(root)/stat") {
            program.startedAt = ProcFSParse.bootedAt(stat: boot).map { $0 + before.startSeconds }
        }
        if case .value(let target) = ProcFSReader.link("\(root)/\(pid)/exe") {
            program.path = ProcFSParse.executablePath(link: target)
        }
        guard program.path != nil || program.arguments.isEmpty == false,
            case .found(let after) = lookup(pid), after.isSameProcess(as: before)
        else { return nil }
        return program
    }

    /// Whether `path`, the name `pid` started under, leads to another file
    /// now, or to none: an update put a new one there. Nil when it could not
    /// be read.
    package func isReplaced(_ path: String, runBy pid: pid_t) -> Bool? {
        var file = stat()
        guard stat("\(root)/\(pid)/exe", &file) == 0 else { return nil }
        var named = stat()
        guard stat(path, &named) == 0 else { return errno == ENOENT || errno == ENOTDIR ? true : nil }
        return named.st_dev != file.st_dev || named.st_ino != file.st_ino
    }

    /// The memory `pid` alone holds, in bytes: what ending it gives back.
    package func ownMemory(_ pid: pid_t) -> UInt64? {
        guard case .value(let status) = ProcFSReader.file("\(root)/\(pid)/status") else { return nil }
        return ProcFSParse.ownMemory(status: status)
    }
}

extension ProcFSParse {
    /// `/proc/<pid>/cmdline`: each argument ends with a NUL.
    static func arguments(commandLine bytes: [UInt8]) -> [String] {
        guard bytes.isEmpty == false else { return [] }
        let whole = bytes.last == 0 ? bytes.dropLast() : bytes[...]
        return whole.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The path `/proc/<pid>/exe` names, without the kernel's note that the
    /// file has gone from there.
    static func executablePath(link target: String) -> String {
        let gone = " (deleted)"
        return target.hasSuffix(gone) ? String(target.dropLast(gone.count)) : target
    }

    /// The boot, in seconds since 1970: the `btime` line of `/proc/stat`.
    static func bootedAt(stat bytes: [UInt8]) -> UInt64? {
        value(of: "btime", in: bytes, end: nil)
    }

    /// `RssAnon` and `RssShmem` of `/proc/<pid>/status`, in bytes. A VM's
    /// memory is one or the other; files it has mapped are not counted.
    static func ownMemory(status bytes: [UInt8]) -> UInt64? {
        guard let own = value(of: "RssAnon:", in: bytes, end: "kB"), let shared = value(of: "RssShmem:", in: bytes, end: "kB")
        else { return nil }
        let (kibibytes, tooMany) = own.addingReportingOverflow(shared)
        let (total, overflow) = kibibytes.multipliedReportingOverflow(by: 1024)
        return tooMany || overflow ? nil : total
    }

    /// The number on the one line that starts with `name`.
    private static func value(of name: String, in bytes: [UInt8], end: String?) -> UInt64? {
        let lines = bytes.split(separator: UInt8(ascii: "\n")).filter { line in
            line.starts(with: name.utf8) && line.dropFirst(name.utf8.count).first.map(isBlank) == true
        }
        guard lines.count == 1, let line = lines.first else { return nil }
        let words = line.dropFirst(name.utf8.count).split(whereSeparator: isBlank)
        guard let number = words.first, words.dropFirst().map({ String(decoding: $0, as: UTF8.self) }) == (end.map { [$0] } ?? [])
        else { return nil }
        return UInt64(String(decoding: number, as: UTF8.self))
    }

    private static func isBlank(_ byte: UInt8) -> Bool { byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") }
}
