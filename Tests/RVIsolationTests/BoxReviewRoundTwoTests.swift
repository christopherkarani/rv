#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import Testing
@testable import RVEgress
@testable import RVIsolation
@testable import RVIsolationCore
import RVHistory

/// Regressions from the box polish review: the homecoming baseline after a
/// refresh, seat refs, and what comes home.
@Suite("Box review, round two")
struct BoxReviewRoundTwoTests {
    static func layout(_ base: URL) throws -> BoxProjectVMLayout {
        BoxProjectVMLayout(stateRoot: base.path, project: try #require(BoxProjectID(String(repeating: "b", count: 32))))
    }

    static func member(_ root: URL, _ relative: String) throws -> BoxVMHomecoming.Member {
        let stamp = try #require(BoxVMHomecoming.stamp(at: root.appendingPathComponent(relative).path))
        return BoxVMHomecoming.Member(path: relative, stamp: stamp, offset: 0)
    }

    // MARK: Guest text on the Mac terminal

    @Test func guestLinesReachTheTerminalWithoutControlCharacters() {
        let text = "rv: kept the box's own version of \u{1B}]0;pwned\u{07}a.txt\u{9B}2J\nrv-box-init: left \u{1B}[2Jx alone\n"
        let lines = BoxGuestInitOutput.ownerLines(text)
        #expect(lines == ["kept the box's own version of ?]0;pwned?a.txt?2J"])
        #expect(BoxGuestInitOutput.printable("a\u{202E}b\u{1B}[31m\nc", keepingNewlines: true) == "a?b?[31m\nc")
        #expect(BoxGuestInitOutput.printable("x\ny") == "x?y")
        #expect(BoxGuestInitOutput.printable("◆ joined · 👩‍💻") == "◆ joined · 👩‍💻")
    }

    // MARK: Preferred ports another program serves

    /// A listener on the wildcard address, as a Mac dev server binds; its port.
    static func wildcardListener() throws -> (fd: Int32, port: Int) {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        try #require(fd >= 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(bound == 0 && listen(fd, 4) == 0)
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return (fd, Int(UInt16(bigEndian: actual.sin_port)))
    }

    @Test func aPortServedOnTheWildcardAddressIsBusy() throws {
        let (fd, port) = try Self.wildcardListener()
        #expect(LoopbackProbe.isServed(port: port))
        close(fd)
        #expect(LoopbackProbe.isServed(port: port) == false)
        #expect(LoopbackProbe.isServed(port: 0), "an impossible port fails closed")
    }

    // MARK: Seat refs stay in the box

    @Test func seatRefsNeverComeHomeWithTheTree() throws {
        #expect(BoxVMHomecoming.isExcluded(".git/refs/heads/rv/codex-1"))
        #expect(BoxVMHomecoming.isExcluded(".git/refs/rv/base/codex-1"))
        #expect(BoxVMHomecoming.isExcluded(".git/logs/refs/heads/rv"))
        #expect(BoxVMHomecoming.isExcluded(".git/refs/heads/main") == false)
        #expect(BoxVMHomecoming.isExcluded(".git/refs/heads/rvx") == false)
        let packed = "# pack-refs with: peeled fully-peeled sorted\naa refs/heads/main\nbb refs/heads/rv/codex-1\n"
            + "cc refs/rv/base/codex-1\n^dd\nee refs/tags/v1\n^ff\n"
        #expect(String(decoding: BoxGuestPlan.packedRefsWithoutSeatRefs(Array(packed.utf8)), as: UTF8.self)
            == "# pack-refs with: peeled fully-peeled sorted\naa refs/heads/main\nee refs/tags/v1\n^ff\n")

        let base = try BoxReviewFixesTests.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        let guest = base.appendingPathComponent("guest")
        let box = base.appendingPathComponent("box")
        try BoxReviewFixesTests.put(guest, "a.txt", "one\n")
        try BoxReviewFixesTests.put(guest, ".git/refs/heads/main", "aa\n")
        try BoxReviewFixesTests.put(guest, ".git/refs/heads/rv/codex-1", "bb\n")
        try BoxReviewFixesTests.put(guest, ".git/refs/rv/home/codex-1", "bb\n")
        try BoxReviewFixesTests.put(guest, ".git/logs/refs/heads/rv/codex-1", "log\n")
        try BoxReviewFixesTests.put(guest, ".git/packed-refs", "aa refs/tags/v1\nbb refs/heads/rv/codex-2\n")
        try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        let archive = try BoxReviewFixesTests.guestTar(guest)
        #expect(BoxReviewFixesTests.apply(archive, box) == nil)
        #expect(try BoxReviewFixesTests.text(box, "a.txt") == "one\n")
        #expect(try BoxReviewFixesTests.text(box, ".git/refs/heads/main") == "aa\n")
        #expect(try BoxReviewFixesTests.text(box, ".git/packed-refs") == "aa refs/tags/v1\n")
        for gone in [".git/refs/heads/rv", ".git/refs/rv", ".git/logs/refs/heads/rv"] {
            #expect(FileManager.default.fileExists(atPath: box.appendingPathComponent(gone).path) == false, "\(gone)")
        }
    }

    // MARK: Secrets inside staged values

    @Test func codexInlineTablesArgsAndURLsLoseTheirSecrets() throws {
        let toml = """
            model = "o3"
            [mcp_servers.api]
            command = "npx"
            args = ["-y", "server", "--api-key", "sk-live-123", "--token=tok-456", "--port", "8080"]
            env = { API_TOKEN = "tok-789", REGION = "eu", REF = "${HOME}", NESTED = { SECRET_X = 'x' } }
            [mcp_servers.web]
            url = "https://mcp.example/sse?token=abc123&team=core"
            http_headers = { Authorization = "Bearer real-token", "X-Trace" = "1" }
            env_vars = ["OPENAI_API_KEY"]
            """
        let (data, masked) = try #require(BoxHomeStaging.apply(.codexConfig, to: Data(toml.utf8)))
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["sk-live-123", "tok-456", "tok-789", "real-token", "abc123", "'x'"] {
            #expect(text.contains(secret) == false, "\(secret)")
        }
        #expect(text.contains(#""--api-key", "rv-masked""#))
        #expect(text.contains(#""--token=rv-masked""#))
        #expect(text.contains(#""--port", "8080""#))
        #expect(text.contains(#"REGION = "eu""#) && text.contains(#"REF = "${HOME}""#))
        #expect(text.contains(#""X-Trace" = "1""#))
        #expect(text.contains("token=rv-masked&team=core"))
        #expect(text.contains(#"env_vars = ["OPENAI_API_KEY"]"#))
        #expect(masked == 6)
    }

    @Test(arguments: ["\n", "\r\n", "\r"]) func aCodexConfigLosesItsSecretsWhateverItsLineEndings(end: String) throws {
        let toml = [
            "model_provider = \"azure\"", "model = \"o3\"", "[mcp_servers.s]", "command = \"npx\"", "args = [", "  \"--token\",",
            "  \"tok-456\" ]", "[mcp_servers.s.env]", "INTERNAL_TOKEN = \"plainvalue\"", "REGION = \"eu\"", "",
        ].joined(separator: end)
        let (data, masked) = try #require(BoxHomeStaging.apply(.codexConfig, to: Data(toml.utf8)))
        let text = String(decoding: data, as: UTF8.self)
        for gone in ["azure", "tok-456", "plainvalue", "\r"] { #expect(text.contains(gone) == false, "\(gone)") }
        #expect(text.contains("model = \"o3\"\n") && text.contains("REGION = \"eu\"\n"))
        #expect(masked == 3)
    }

    /// Rewritten strings stay TOML, and an escape in one argument does not
    /// keep the secret beside it from being read.
    @Test func aMaskedArgumentListKeepsItsEscapes() throws {
        let line = #"args = ["--token", "abc", "line1\nline2\r\u001B[1m\U0001F600"]"#
        let masked = try #require(BoxHomeSecretMask.tomlLine(line)).0
        #expect(masked == #"args = ["--token", "rv-masked", "line1\nline2\r\u001B[1m"# + "\u{1F600}\"]")
        #expect(BoxHomeSecretMask.stringValue(#""\u00""#) == nil)
        #expect(CodexConfigFile.tomlString("a\n\"b\"\\") == #""a\n\"b\"\\""#)
    }

    @Test func mcpJSONArgsHeadersAndURLsLoseTheirSecrets() throws {
        let json = """
            {"mcpServers": {
              "remote": {"command": "npx", "args": ["mcp-remote", "https://x.example/mcp?api_key=k1", "--header",
                "Authorization: Bearer t1", "--client-secret", "s1", "--header", "Authorization: Bearer ${TOKEN}"]},
              "web": {"serverUrl": "https://y.example/sse?token=t2#frag"}
            }}
            """
        let (data, masked) = try #require(BoxHomeStaging.apply(.claudeMCP, to: Data(json.utf8)))
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["k1", "t1", "s1", "t2"] { #expect(text.contains(secret) == false, "\(secret)") }
        #expect(text.contains("${TOKEN}"))
        #expect(text.contains("#frag"))
        #expect(masked == 4)
    }

    // MARK: Build folders: folders only, target only beside a build file

    @Test func onlyBuildFoldersAreLeftOutOfAMacCopy() {
        let none: (String) -> Bool = { _ in false }
        #expect(BoxGuestPlan.skipsInCopy("node_modules", isDirectory: { true }, hasSibling: none))
        #expect(BoxGuestPlan.skipsInCopy("node_modules", isDirectory: { false }, hasSibling: none) == false)
        #expect(BoxGuestPlan.skipsInCopy("target", isDirectory: { true }, hasSibling: none) == false)
        for file in BoxGuestPlan.targetBuildFiles {
            #expect(BoxGuestPlan.skipsInCopy("target", isDirectory: { true }, hasSibling: { $0 == file }))
        }
        #expect(BoxGuestPlan.skipsInCopy("src", isDirectory: { true }, hasSibling: none) == false)
    }

    @Test func theReviewKeepsSourceNamedLikeBuildFoldersAndNamesTheBoxsBuildOutput() throws {
        let base = try BoxReviewFixesTests.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        let saved = base.appendingPathComponent("saved")
        let box = base.appendingPathComponent("box")
        for root in [saved, box] {
            try BoxReviewFixesTests.put(root, "docs/target/plan.md", "plan\n")
            try BoxReviewFixesTests.put(root, "rust/Cargo.toml", "[package]\n")
        }
        // The box: edits a source `target` folder, writes a file named like
        // a build folder, and builds (node_modules, Rust target).
        try BoxReviewFixesTests.put(box, "docs/target/plan.md", "plan, edited\n")
        try BoxReviewFixesTests.put(box, "notes/node_modules", "a file, not a folder\n")
        try BoxReviewFixesTests.put(box, "node_modules/pkg/index.js", "x\n")
        try BoxReviewFixesTests.put(box, "rust/target/debug/app", "bin\n")
        let review = try BoxHomecomingScan.review(savedRoot: saved.path, boxRoot: box.path, startedAt: Date.distantPast).get()
        // Both sides were written after `startedAt`: the edit is listed as
        // one of yours kept; what matters is that it is listed at all.
        let paths = Set((review.items.flatMap(\.changes) + review.yours).map(\.relative))
        #expect(paths.contains("docs/target/plan.md"))
        #expect(paths.contains("notes/node_modules"))
        #expect(paths.contains { $0.hasPrefix("node_modules") || $0.hasPrefix("rust/target") } == false)
        #expect(review.buildOutput == ["node_modules", "rust/target"])
        let size = BoxCopySize.measure(box.path)
        #expect(size.files == 3, "plan.md, Cargo.toml, notes/node_modules and nothing under the build folders")
    }

    // MARK: rv box sent

    @Test func uploadRowsNameTheMetersWorkspace() {
        let line = ProjectUploadMeter.Line.counting(host: "paste.example", total: 10)
        #expect(line.auditEvent(time: Date(timeIntervalSince1970: 0), workspace: "W1").workspace == "W1")
        #expect(line.auditEvent(time: Date(timeIntervalSince1970: 0)).workspace == nil)
    }

    // MARK: Refresh vs the homecoming baseline

    /// A boot's refresh brought a Mac edit into the guest: once the holder
    /// promotes the launch's record, that name matches the baseline and does
    /// not come home (where it would turn back a later Mac edit).
    @Test func aRefreshedNameMatchesTheBaselineTheBootPromotes() throws {
        let base = try BoxReviewFixesTests.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        let box = base.appendingPathComponent("box")
        try BoxReviewFixesTests.put(box, "a.txt", "v0\n")
        let layout = try Self.layout(base)
        try FileManager.default.createDirectory(atPath: layout.directory, withIntermediateDirectories: true)
        BoxVMHomecoming.recordFirstCopy(layout: layout, boxRoot: box.path)
        // A Mac edit reaches the box volume; the next launch records it.
        try BoxReviewFixesTests.put(box, "a.txt", "v1 longer\n", touchLater: true)
        BoxVMHomecoming.recordNextBaseline(layout: layout, boxRoot: box.path)
        #expect(FileManager.default.fileExists(atPath: layout.homecomingNextBaseline))
        let refreshed = try Self.member(box, "a.txt")
        let old = BoxVMHomecoming.readBaseline(layout.homecomingBaseline)
        #expect(BoxVMHomecoming.plan([refreshed], baseline: old).writes.map(\.path) == ["a.txt"])
        // The launch booted: the holder renames the record into place.
        #expect(rename(layout.homecomingNextBaseline, layout.homecomingBaseline) == 0)
        let promoted = BoxVMHomecoming.readBaseline(layout.homecomingBaseline)
        #expect(BoxVMHomecoming.plan([refreshed], baseline: promoted).writes.isEmpty)
    }

    @Test func anUnreadableBoxVolumeLeavesNoStaleNextBaseline() throws {
        let base = try BoxReviewFixesTests.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        let layout = try Self.layout(base)
        try FileManager.default.createDirectory(atPath: layout.homecoming, withIntermediateDirectories: true)
        _ = FileManager.default.createFile(atPath: layout.homecomingNextBaseline, contents: Data("{}".utf8))
        BoxVMHomecoming.recordNextBaseline(layout: layout, boxRoot: base.appendingPathComponent("missing").path)
        #expect(FileManager.default.fileExists(atPath: layout.homecomingNextBaseline) == false)
    }
}
