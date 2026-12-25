#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import Testing
@testable import RVIsolation
@testable import RVSecrets

/// Review findings on the box work, round 2: the git secret is never
/// leased unpinned, the box copy mask fails closed, placeholders are
/// matched exactly and stay stable per project, the warm VM keeps no stale
/// relays, the holder's output queue is bounded, and the VM's edits come
/// home into the box copy.
@Suite("Box review fixes")
struct BoxReviewFixesTests {
    // MARK: 1. The git secret is pinned or not staged

    @Test func theGitSecretIsNeverLeasedForAllOfGitHub() throws {
        let secrets = try SecretsFixture(BoxAgentLaunchCanaryTests.secrets)
        defer { secrets.tearDown() }
        let broker = SecretLaunchBroker(
            configDirectory: secrets.directory, resolver: BoxAgentLaunchCanaryTests.resolver,
            transport: RecordingUpstream(status: 200).transport, peers: .fixed(.member), workspace: nil)
        defer { broker.stop() }
        // Not a box agent (no narrowing): the login stages, git does not.
        let plain = try broker.lease(names: ["CLAUDE_CODE_OAUTH_TOKEN", "RV_GIT_GITHUB"], agent: "claude").get()
        #expect(plain.environment.contains { $0.name == "CLAUDE_CODE_OAUTH_TOKEN" })
        #expect(plain.environment.contains { $0.name == "RV_GIT_GITHUB" } == false)
        #expect(plain.environment.contains { $0.name == "RV_GIT_GITHUB_URL" } == false)
        // A narrowing that names no repository is no narrowing.
        let owner = try broker.lease(
            names: ["RV_GIT_GITHUB"], agent: "claude",
            narrowing: ["RV_GIT_GITHUB": URL(string: "https://github.com/acme")!]).get()
        #expect(owner.placeholders.isEmpty)
        // Asked for by name outside a box: refused, not dropped.
        guard case .failure(.gitNotNarrowed("RV_GIT_GITHUB")) = broker.lease(
            names: ["RV_GIT_GITHUB"], agent: nil, placeholdersOnly: true)
        else {
            Issue.record("expected the unpinned git secret to be refused")
            return
        }
        // Pinned to one repository it stages.
        let pinned = try broker.lease(
            names: ["RV_GIT_GITHUB"], agent: "claude",
            narrowing: ["RV_GIT_GITHUB": URL(string: "https://github.com/acme/app.git")!]).get()
        #expect(pinned.placeholders.count == 1)
    }

    // MARK: 6. The box copy mask fails closed

    @Test func aDotenvTheMaskCannotReadRefusesTheCopy() throws {
        let root = try Self.tree()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.put(root, "deep/a/b/c/d/e/f/node_modules/x/.env", "TOKEN=sk-proj-abcdefghijklmnopqrstuvwx\n")
        let manifest = try BoxCopySecretMask.maskTree(root: root, mint: BoxMaskMint.standard).get()
        #expect(manifest.swaps.map(\.file) == ["deep/a/b/c/d/e/f/node_modules/x/.env"])
        try Self.put(root, "big/.env.local", "TOKEN=sk-proj-abcdefghijklmnopqrstuvwx\n" + String(repeating: "#", count: 200))
        guard case .failure(.unreadable("big/.env.local")) = BoxCopySecretMask.maskTree(
            root: root, mint: BoxMaskMint.standard, maximumBytes: 100)
        else {
            Issue.record("an oversized .env must refuse the copy")
            return
        }
        try FileManager.default.removeItem(at: root.appendingPathComponent("big"))
        try Data([0x54, 0x3d, 0xff, 0xfe]).write(to: root.appendingPathComponent("prod.env"))
        guard case .failure(.unreadable("prod.env")) = BoxCopySecretMask.maskTree(root: root, mint: BoxMaskMint.standard)
        else {
            Issue.record("a .env that is not text must refuse the copy")
            return
        }
    }

    // MARK: 8. Placeholders matched exactly

    @Test func onlyAWholePlaceholderCountsAsOne() {
        let token = String(repeating: "a", count: 32)
        #expect(BoxAgentLaunchStaging.isPlaceholderOrGateway("sk-ant-oat01-rvph_\(token)"))
        #expect(BoxAgentLaunchStaging.isPlaceholderOrGateway("rvph_\(token)"))
        #expect(BoxAgentLaunchStaging.isPlaceholderOrGateway("http://127.0.0.1:4100/s/X"))
        #expect(BoxAgentLaunchStaging.isPlaceholderOrGateway("real-secret-rvph_") == false)
        #expect(BoxAgentLaunchStaging.isPlaceholderOrGateway("rvph_\(token)-and-a-real-tail") == false)
        #expect(BoxAgentLaunchStaging.isPlaceholderOrGateway("sk real rvph_\(token)") == false)
        #expect(BoxAgentLaunchStaging.isPlaceholderOrGateway("rvph_\(token)rvph_\(token)") == false)
    }

    // MARK: 9. Stable placeholders per project

    @Test func theSameValueMasksToTheSamePlaceholderInOneProject() throws {
        let key = [UInt8](repeating: 7, count: 32)
        let mint = BoxMaskMint.stable(key: key, project: "/p")
        let one = try #require(mint(".env", "OPENAI_API_KEY", "sk-proj-abcdefghijklmnopqrstuvwx", "sk-proj-"))
        let two = try #require(mint(".env", "OPENAI_API_KEY", "sk-proj-abcdefghijklmnopqrstuvwx", "sk-proj-"))
        #expect(one.placeholder == two.placeholder)
        #expect(one.placeholder.text.hasSuffix("rvph_" + one.placeholder.token))
        #expect(BoxAgentLaunchStaging.isPlaceholder(one.placeholder.text))
        #expect(one.gateway != nil)
        let other = try #require(BoxMaskMint.stable(key: key, project: "/q")(
            ".env", "OPENAI_API_KEY", "sk-proj-abcdefghijklmnopqrstuvwx", "sk-proj-"))
        #expect(other.placeholder != one.placeholder)
        let rotated = try #require(mint(".env", "OPENAI_API_KEY", "sk-proj-zzzzzzzzzzzzzzzzzzzzzzzz", "sk-proj-"))
        #expect(rotated.placeholder != one.placeholder)
        // The install key persists, so a later session mints the same.
        let config = try Self.tree()
        defer { try? FileManager.default.removeItem(at: config) }
        let first = BoxMaskMint.forProject("/p", configDirectory: config)(".env", "X_TOKEN", "abc123secretvalue", "")
        let second = BoxMaskMint.forProject("/p", configDirectory: config)(".env", "X_TOKEN", "abc123secretvalue", "")
        #expect(first?.placeholder == second?.placeholder)
    }

    // MARK: 5. No stale relays

    @Test func aDetachedSessionComesBackOnlyOnTheSameRelays() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [1, 2], environment: ["A=1"], now: 0)
        holder.ready(now: 0)
        holder.detach(1)
        // Same rv services: reattach.
        #expect(holder.admit(agent: "claude", relayPorts: [1, 2], environment: ["A=1"], now: 1) == .reattach(session: 1))
        holder.detach(1)
        // A new run (new proxy port): the stale session ends with the VM.
        #expect(holder.admit(agent: "claude", relayPorts: [3, 2], environment: ["A=2"], now: 2)
            == .start(session: 2, ordinal: 0, stopFirst: true, action: .boot, ending: [1]))
        #expect(holder.sessions.map(\.id) == [2])
        #expect(holder.bootedRelayPorts == [3, 2])
    }

    /// A run that stepped away stays up (parked), so its rv services live:
    /// any later run of the agent takes the session back, and a run of
    /// another agent joins on a lane instead of ending it.
    @Test func aParkedSessionComesBackToAnyRunOfItsAgent() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "pi", relayPorts: [1, 2], environment: ["A=1"], now: 0)
        holder.ready(now: 0)
        holder.detach(1, parked: true)
        #expect(holder.openRelayPorts == [1, 2])
        #expect(holder.admit(agent: "claude", relayPorts: [3, 2], environment: ["A=2"], now: 1)
            == .start(session: 2, ordinal: 1, stopFirst: false, action: .reattach, lane: 0, lanePorts: [3]))
        #expect(holder.admit(agent: "pi", relayPorts: [4, 2], environment: ["A=3"], now: 2) == .reattach(session: 1))
        // Its parked run went: the old rule again (same services only).
        holder.detach(1)
        holder.unpark(1)
        _ = holder.end(2, now: 3)
        #expect(holder.admit(agent: "pi", relayPorts: [5, 2], environment: ["A=4"], now: 4)
            == .start(session: 3, ordinal: 0, stopFirst: true, action: .boot, ending: [1]))
    }

    @Test func theSteppedAwayMarkerIsTakenOutOfTheStream() {
        let marker = BoxSteppedAway.marker
        var scanner = BoxSteppedAway.Scanner()
        #expect(scanner.feed(Array("abc".utf8)) == (Array("abc".utf8), false))
        #expect(scanner.feed(Array("x".utf8) + marker + Array("y".utf8)) == (Array("xy".utf8), true))
        // Split across two reads: the half already out is closed with BEL.
        var split = BoxSteppedAway.Scanner()
        #expect(split.feed(Array(marker[..<5])) == (Array(marker[..<5]), false))
        #expect(split.feed(Array(marker[5...]) + [0x7a]) == ([0x07, 0x7a], true))
        var none = BoxSteppedAway.Scanner()
        #expect(none.feed(Array("\u{1b}]0;title\u{07}".utf8)).found == false)
    }

    @Test func theLastSessionEndingStopsTheVM() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [1], now: 0)
        _ = holder.admit(agent: "codex", relayPorts: [1], now: 0)
        holder.ready(now: 1)
        #expect(holder.end(1, now: 2) == .nothing)
        #expect(holder.end(2, now: 3) == .stop)
        #expect(holder.warmth == .cold)
        #expect(holder.bootedRelayPorts == nil)
    }

    // MARK: 7. Bounded output queue

    @Test func aRunThatFallsBehindIsDropped() {
        var queue = BoxOutboundQueue(limit: 10)
        let first = queue.push([1, 2, 3, 4])
        let second = queue.push([5, 6, 7, 8])
        #expect(first && second)
        let taken = queue.takeAll()
        #expect(taken == [[1, 2, 3, 4], [5, 6, 7, 8]])
        let full = queue.push(Array(repeating: 0, count: 10))
        let over = queue.push([1])
        #expect(full && over == false)
        #expect(queue.overflowed && queue.isEmpty)
        let after = queue.push([1])
        #expect(after == false, "dropped for good")
    }
}

// MARK: - 9. Homecoming from the VM

extension BoxReviewFixesTests {
    /// The guest's own tar (the holder's exact argv, run here) comes into
    /// the box copy: what the agent changed lands, what you changed on the
    /// Mac since the VM's copy stays, deletions follow the baseline, build
    /// folders never move.
    @Test func theGuestTreeComesHomeAgainstTheBaseline() throws {
        let base = try Self.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        let guest = base.appendingPathComponent("guest")
        let box = base.appendingPathComponent("box")
        for root in [guest, box] {
            try Self.put(root, "README.md", "hello\n")
            try Self.put(root, "src/app.swift", "let a = 1\n")
            try Self.put(root, "src/old.swift", "old\n")
            try Self.put(root, "notes.txt", "mine\n")
        }
        // The first copy: guest and box agree, mtimes kept as cp -a keeps them.
        for relative in ["README.md", "src/app.swift", "src/old.swift", "notes.txt"] {
            try Self.sameTime(guest.appendingPathComponent(relative), box.appendingPathComponent(relative))
        }
        let baseline = try #require(BoxVMHomecoming.stamps(of: guest.path))
        // In the VM: the agent edits, adds, deletes, builds.
        try Self.put(guest, "src/app.swift", "let a = 2\n", touchLater: true)
        try Self.put(guest, "src/new.swift", "new\n")
        try FileManager.default.removeItem(at: guest.appendingPathComponent("src/old.swift"))
        try Self.put(guest, "node_modules/left/index.js", "linux build\n")
        try Self.put(guest, "pkg/a/node_modules/x.js", "nested build\n")
        try FileManager.default.createSymbolicLink(atPath: guest.appendingPathComponent("etc-link").path, withDestinationPath: "/etc")
        // On the Mac, since the copy: you edited notes.txt.
        try Self.put(box, "notes.txt", "mine, edited on the Mac\n", touchLater: true)
        try Self.put(box, "node_modules/mac/index.js", "mac build\n")

        let archive = try Self.guestTar(guest)
        let fd = open(archive.path, O_RDONLY)
        defer { close(fd) }
        let result = try BoxVMHomecoming.apply(archive: fd, boxRoot: box.path, baseline: baseline).get()

        #expect(try Self.text(box, "src/app.swift") == "let a = 2\n")
        #expect(try Self.text(box, "src/new.swift") == "new\n")
        #expect(FileManager.default.fileExists(atPath: box.appendingPathComponent("src/old.swift").path) == false)
        #expect(try Self.text(box, "notes.txt") == "mine, edited on the Mac\n", "your edit is not turned back")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: box.appendingPathComponent("etc-link").path) == "/etc")
        #expect(FileManager.default.fileExists(atPath: box.appendingPathComponent("node_modules/left").path) == false)
        #expect(FileManager.default.fileExists(atPath: box.appendingPathComponent("pkg/a/node_modules").path) == false)
        #expect(try Self.text(box, "node_modules/mac/index.js") == "mac build\n")
        #expect(result.baseline["src/new.swift"] != nil)
        #expect(result.baseline.keys.contains { $0.contains("node_modules") } == false)
        // Brought home again with the new baseline: nothing to do.
        let again = try BoxVMHomecoming.apply(archive: fd, boxRoot: box.path, baseline: result.baseline).get()
        #expect(again.plan == BoxVMHomecoming.Plan())
    }

    /// Without a baseline nothing is removed: rv can't tell a file the
    /// agent deleted from one you added on the Mac.
    @Test func withoutABaselineNothingIsRemoved() throws {
        let base = try Self.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        let guest = base.appendingPathComponent("guest")
        let box = base.appendingPathComponent("box")
        try Self.put(guest, "a.txt", "from the box\n")
        try Self.put(box, "mine.txt", "added on the Mac\n")
        let archive = try Self.guestTar(guest)
        let fd = open(archive.path, O_RDONLY)
        defer { close(fd) }
        _ = try BoxVMHomecoming.apply(archive: fd, boxRoot: box.path, baseline: nil).get()
        #expect(try Self.text(box, "a.txt") == "from the box\n")
        #expect(try Self.text(box, "mine.txt") == "added on the Mac\n")
    }

    /// The archive is the VM's: a name that climbs out, a write through a
    /// link it planted, or a short archive brings nothing home.
    @Test func aHostileArchiveWritesNothingOutsideTheBoxCopy() throws {
        let base = try Self.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        let box = base.appendingPathComponent("box")
        let outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        let climbing = try Self.archive(base, [.file("../escape.txt", "x")])
        #expect(Self.apply(climbing, box) == .unsafeName("../escape.txt"))
        let absolute = try Self.archive(base, [.file("/tmp/abs.txt", "x")])
        #expect(Self.apply(absolute, box) == .unsafeName("/tmp/abs.txt"))

        let throughLink = try Self.archive(base, [.link("evil", outside.path), .file("evil/pwn.txt", "x")])
        #expect(Self.apply(throughLink, box) == .notWritten("evil/pwn.txt"))
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("pwn.txt").path) == false)

        let whole = try Data(contentsOf: try Self.archive(base, [.file("a.txt", "hello")]))
        let short = base.appendingPathComponent("short.tar")
        try whole.prefix(700).write(to: short)
        guard case .malformed = Self.apply(short, box) else {
            Issue.record("a short archive must be refused")
            return
        }
        #expect(FileManager.default.fileExists(atPath: box.appendingPathComponent("a.txt").path) == false)
    }

    /// GNU tar writes a time before 1970 as a negative base-256 number.
    @Test func aFileDatedBefore1970ComesHome() throws {
        let base = try Self.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        let box = base.appendingPathComponent("box")
        try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        let archive = try Self.archive(base, [.file("old.txt", "x"), .file("new.txt", "y")]) { block in
            block.replaceSubrange(136..<148, with: [UInt8](repeating: 0xff, count: 11) + [0xfe])
        }
        let fd = open(archive.path, O_RDONLY)
        defer { close(fd) }
        #expect(try BoxVMHomecoming.members(descriptor: fd).get().first?.stamp.mtime == -2)
        #expect(Self.apply(archive, box) == nil)
        #expect(try Self.text(box, "new.txt") == "y")
        let field: [UInt8] = [0xff] + [UInt8](repeating: 0, count: 11)
        #expect(BoxVMHomecoming.time(field[...]) == nil, "past what a time holds")
    }

    @Test func aMemberSizePastTheArchiveIsRefused() throws {
        let base = try Self.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        let archive = try Self.archive(base, [.file("a.txt", "x")]) { block in
            block.replaceSubrange(124..<136, with: [0x80, 0, 0, 0] + [UInt8](repeating: 0xff, count: 8))
        }
        #expect(Self.apply(archive, base.appendingPathComponent("box")) == .malformed("a member ends early"))
    }

    /// A Mac records a link as 0755, the guest's tar as 0777.
    @Test func aLinkIsItsTarget() {
        func link(_ mode: UInt16, _ target: String) -> BoxVMHomecoming.Stamp {
            BoxVMHomecoming.Stamp(kind: .symlink, mode: mode, size: 0, mtime: Int64(mode), target: target)
        }
        let member = BoxVMHomecoming.Member(path: "lnk", stamp: link(0o777, "a"), offset: 0)
        #expect(BoxVMHomecoming.plan([member], baseline: ["lnk": link(0o755, "a")]).writes.isEmpty)
        #expect(BoxVMHomecoming.plan([member], baseline: ["lnk": link(0o777, "b")]).writes == [member])
    }

    @Test func bringHomeClaimsTheArchiveAndKeepsTheBaseline() throws {
        let base = try Self.tree()
        defer { try? FileManager.default.removeItem(at: base) }
        let guest = base.appendingPathComponent("guest")
        let box = base.appendingPathComponent("box")
        try Self.put(guest, "a.txt", "one\n")
        try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        let layout = BoxProjectVMLayout(stateRoot: base.path, project: try #require(BoxProjectID(String(repeating: "a", count: 32))))
        try FileManager.default.createDirectory(atPath: layout.homecoming, withIntermediateDirectories: true)
        #expect(BoxVMHomecoming.bringHome(layout: layout, boxRoot: box.path) == nil, "no archive, nothing to do")
        try FileManager.default.moveItem(at: try Self.guestTar(guest), to: URL(fileURLWithPath: layout.homecomingArchive))
        #expect(BoxVMHomecoming.bringHome(layout: layout, boxRoot: box.path)?.contains("rv review") == true)
        #expect(try Self.text(box, "a.txt") == "one\n")
        #expect(FileManager.default.fileExists(atPath: layout.homecomingArchive) == false)
        #expect(BoxVMHomecoming.readBaseline(layout.homecomingBaseline)?["a.txt"] != nil)
    }
}

// MARK: - Helpers

extension BoxReviewFixesTests {
    static func tree() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-fix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func put(_ root: URL, _ relative: String, _ text: String, touchLater: Bool = false) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if touchLater {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: url.path)
        }
    }

    static func text(_ root: URL, _ relative: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    static func sameTime(_ source: URL, _ copy: URL) throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: copy.path)
    }

    /// Runs the holder's guest argv on `root` and returns the tar it wrote.
    static func guestTar(_ root: URL) throws -> URL {
        let output = root.deletingLastPathComponent().appendingPathComponent("tree-\(UUID().uuidString).tar")
        _ = FileManager.default.createFile(atPath: output.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let arguments = macTar(BoxProjectExport.guestArguments(projectPath: root.path))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        #if os(macOS)
        process.environment = ["COPYFILE_DISABLE": "1", "PATH": "/usr/bin:/bin"]
        #endif
        process.standardOutput = handle
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return output
    }

    /// The guest argv is for GNU tar in the Linux guest. macOS bsdtar
    /// refuses `--hard-dereference`/`--no-wildcards` and cannot write GNU
    /// format, so the Mac stand-in writes ustar (same headers for the
    /// short names these trees use) and no AppleDouble entries.
    static func macTar(_ arguments: [String]) -> [String] {
        #if !os(macOS)
        return arguments
        #else
        return arguments.flatMap { argument -> [String] in
            switch argument {
            case "--hard-dereference", "--no-wildcards": []
            case "--format=gnu": ["--format=ustar", "--no-mac-metadata"]
            default: [argument]
            }
        }
        #endif
    }

    enum Member {
        case file(String, String)
        case link(String, String)
    }

    /// A hand-built GNU tar, for archives a real tree can't produce.
    /// `edit` changes the first header before its checksum.
    static func archive(_ base: URL, _ members: [Member], edit: (inout [UInt8]) -> Void = { _ in }) throws -> URL {
        var bytes: [UInt8] = []
        func header(_ name: String, type: UInt8, size: Int, link: String) -> [UInt8] {
            var block = [UInt8](repeating: 0, count: 512)
            func put(_ text: String, at offset: Int, width: Int) {
                for (index, byte) in text.utf8.prefix(width).enumerated() { block[offset + index] = byte }
            }
            put(name, at: 0, width: 100)
            put("0000644", at: 100, width: 8)
            put("0000000", at: 108, width: 8)
            put("0000000", at: 116, width: 8)
            put(String(format: "%011o", size), at: 124, width: 12)
            put(String(format: "%011o", 1_700_000_000), at: 136, width: 12)
            block[156] = type
            put(link, at: 157, width: 100)
            put("ustar  ", at: 257, width: 8)
            if bytes.isEmpty { edit(&block) }
            for index in 148..<156 { block[index] = 32 }
            let sum = block.reduce(0) { $0 + Int($1) }
            put(String(format: "%06o", sum), at: 148, width: 6)
            block[154] = 0
            return block
        }
        for member in members {
            switch member {
            case .file(let name, let text):
                let data = Array(text.utf8)
                bytes += header(name, type: UInt8(ascii: "0"), size: data.count, link: "")
                bytes += data + [UInt8](repeating: 0, count: (512 - data.count % 512) % 512)
            case .link(let name, let target):
                bytes += header(name, type: UInt8(ascii: "2"), size: 0, link: target)
            }
        }
        bytes += [UInt8](repeating: 0, count: 1024)
        let url = base.appendingPathComponent("hand-\(UUID().uuidString).tar")
        try Data(bytes).write(to: url)
        return url
    }

    static func apply(_ archive: URL, _ box: URL) -> BoxVMHomecoming.Failure? {
        let fd = open(archive.path, O_RDONLY)
        defer { close(fd) }
        if case .failure(let failure) = BoxVMHomecoming.apply(archive: fd, boxRoot: box.path, baseline: nil) {
            return failure
        }
        return nil
    }
}
