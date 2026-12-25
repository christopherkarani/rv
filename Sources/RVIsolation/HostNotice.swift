#if os(macOS) || os(Linux)
#if canImport(Darwin)
import Darwin
#else
import CRVLinux
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolationCore
import Synchronization

/// What a workspace host has to tell its owner while it opens a project: a
/// file left out of the box, a box that was cut off. It has no terminal, so
/// on Linux the rv that starts it listens (`HostEar`). A Mac's host says it
/// to nobody.
enum HostNotice {
    /// Starts each of them, which sets them apart from everything else a
    /// host may write there.
    static let mark = "rv-host: "

    static func tell(_ words: String) {
        StderrWriter.write(Data((mark + words.replacingOccurrences(of: "\n", with: " ") + "\n").utf8))
    }

    /// The project is open. Whoever listened goes away now, and nothing the
    /// host starts later may write into a pipe without a reader.
    static func finished() {
        #if os(Linux)
        var status = stat()
        guard fstat(STDERR_FILENO, &status) == 0, status.st_mode & S_IFMT == S_IFIFO else { return }
        guard let null = OwnedDescriptor(open("/dev/null", O_WRONLY | O_CLOEXEC)) else { return }
        _ = dup2(null.raw, STDERR_FILENO)
        #endif
    }
}

#if os(Linux)
/// The other end of the pipe a new host has as its standard error.
final class HostEar: Sendable {
    /// What a host has said so far.
    struct Heard: ~Copyable {
        /// More than this is no notice, and is read but not kept.
        static let limit = 16 << 10
        private(set) var bytes: [UInt8] = []
        private var end: OwnedDescriptor?

        mutating func start(_ end: consuming OwnedDescriptor?) {
            self.end = end
            bytes = []
        }

        /// Takes what has come so far.
        mutating func listen() {
            guard let descriptor = end?.raw else { return }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while true {
                let count = read(descriptor, &buffer, buffer.count)
                if count > 0 {
                    bytes += buffer.prefix(min(count, max(0, Self.limit - bytes.count)))
                } else if count == 0 || errno != EINTR {
                    return
                }
            }
        }
    }

    private let heard = Mutex(Heard())

    /// `WorkspaceHostLauncher.spawn`, listening. Without a pipe the host
    /// starts all the same.
    func spawn(_ executable: URL, _ workspace: String) -> Result<pid_t, WorkspaceHostFailure> {
        var ends: [Int32] = [-1, -1]
        guard rv_linux_pipe(&ends) == 0, let hosts = OwnedDescriptor(ends[1]) else {
            return WorkspaceHostLauncher.spawn(executable: executable, workspace: workspace)
        }
        _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)
        heard.withLock { [ours = ends[0]] in $0.start(OwnedDescriptor(ours)) }
        return WorkspaceHostLauncher.spawn(executable: executable, workspace: workspace, errors: hosts.raw)
    }

    /// Takes what has come so far, so that the host never waits for room.
    func listen() {
        heard.withLock { $0.listen() }
    }

    /// The notices, without the mark, as text a terminal can take.
    func notices() -> [String] {
        listen()
        return Self.notices(in: heard.withLock { $0.bytes })
    }

    static func notices(in bytes: [UInt8]) -> [String] {
        String(decoding: bytes, as: UTF8.self).split(separator: "\n").compactMap { line in
            guard line.hasPrefix(HostNotice.mark) else { return nil }
            return String(String.UnicodeScalarView(
                line.dropFirst(HostNotice.mark.count).unicodeScalars.filter { DisplayedText.needsEscape($0) == false }))
        }
    }
}
#endif
#endif
