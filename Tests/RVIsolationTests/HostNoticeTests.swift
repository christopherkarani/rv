#if os(Linux)
import Foundation
import Glibc
import Testing
@testable import RVIsolation

/// What a workspace host says while it opens a project reaches the rv that
/// started it, and nothing else it writes does.
@Suite("A workspace host's notices")
struct HostNoticeTests {
    @Test func onlyMarkedLinesAreNoticesAndTheyArePlainText() {
        let said = "rv-host: left \"pipe\" out\nSwift/x.swift:3: Fatal error\n\nrv-host: a \u{1B}[31mred\u{1B}[0m name\nrv-host:no space\n"
        #expect(HostEar.notices(in: Array(said.utf8)) == ["left \"pipe\" out", "a [31mred[0m name"])
        #expect(HostEar.notices(in: []).isEmpty)
        #expect(HostEar.notices(in: [0xFF, 0x0A] + Array("rv-host: after\n".utf8)) == ["after"])
    }

    /// A program in the host's place, started as a host is.
    private func hear(_ script: String, listening: (HostEar) -> Void = { _ in }) throws -> [String] {
        let folder = try BoxReviewFixesTests.tree()
        defer { try? FileManager.default.removeItem(at: folder) }
        let host = folder.appendingPathComponent("host")
        try ProjectCopyFixture.write(host.path, "#!/bin/sh\n" + script + "\n", mode: 0o755)
        let ear = HostEar()
        let pid = try ear.spawn(host, "/w").get()
        listening(ear)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        #expect(status == 0)
        return ear.notices()
    }

    @Test func theStarterHearsThem() throws {
        #expect(try hear("echo \"rv-host: opened $2\" >&2; echo noise >&2; echo 'rv-host: not here'") == ["opened /w"])
    }

    /// A host that writes more than a pipe holds is never stuck on it, and
    /// what it wrote first is kept.
    @Test func aTalkativeHostIsNotHeldUp() throws {
        let heard = try hear("echo 'rv-host: first' >&2; head -c 300000 /dev/zero | tr '\\0' x >&2") { ear in
            for _ in 0..<100 {
                ear.listen()
                usleep(20_000)
            }
        }
        #expect(heard == ["first"])
    }
}
#endif
