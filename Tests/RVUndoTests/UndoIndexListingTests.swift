import Foundation
import RVDomain
import Testing
@testable import RVUndo

/// The byte reader against the reader it replaced, on what git prints.
@Suite("Reading a large index", .enabled(if: hasGit))
struct UndoIndexListingTests {
    static let arguments = ["ls-files", "-s", "--debug", "-z"]

    /// A repository with every kind of entry the listing can hold.
    static func makeOddRepo(_ scratch: Scratch) throws {
        try scratch.makeRepo()
        for name in [
            "with space.txt", "tab\tin it", "new\nline", "\"quoted\"", "back\\slash", "é/日本.txt", "\u{301}accent", "-dash",
            "  mtime: 1:2", "deep/er/x",
        ] {
            try scratch.write("repo/" + name, name)
        }
        try scratch.write("repo/run.sh", "x\n", mode: 0o755)
        symlink("a.txt", scratch.path("repo/link"))
        try scratch.git(["add", "-A"])
        let head = try scratch.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        try scratch.git(["update-index", "--add", "--cacheinfo", "160000,\(head),module"])
        try scratch.git(["commit", "-q", "-m", "odd names"])
        try scratch.write("repo/later.txt", "later\n")
        try scratch.git(["add", "-N", "later.txt"])
        try scratch.git(["update-index", "--skip-worktree", "run.sh"])
        try scratch.git(["update-index", "--assume-unchanged", "link"])
    }

    @Test("every kind of entry reads as before: odd names, links, a submodule, intent-to-add, sparse")
    func sameAsBefore() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try Self.makeOddRepo(scratch)
        let text = try scratch.git(Self.arguments)
        let entries = try #require(UndoIndexListing.parse(Data(text.utf8)))
        #expect(entries == OldIndexListing.parse(Data(text.utf8)))
        #expect(entries.count == 15)
        let byPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
        #expect(byPath["new\nline"]?.isFile == true)
        #expect(byPath["link"]?.isLink == true)
        #expect(byPath["module"]?.mode == "160000")
        #expect(byPath["later.txt"]?.flags ?? 0 & (1 << 29) != 0)
        #expect(byPath["deep/er/x"]?.components == ["deep", "er", "x"])
        #expect(byPath["\u{301}accent"]?.components == ["\u{301}accent"])
        #expect(byPath["run.sh"].map { $0.flags & (1 << 30) != 0 } == true)
    }

    @Test("a conflict's three stages read as before")
    func conflictStages() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeRepo()
        try scratch.git(["checkout", "-q", "-b", "other"])
        try scratch.write("repo/a.txt", "other\n")
        try scratch.git(["commit", "-q", "-a", "-m", "other"])
        try scratch.git(["checkout", "-q", "main"])
        try scratch.write("repo/a.txt", "main\n")
        try scratch.git(["commit", "-q", "-a", "-m", "main"])
        try scratch.git(["merge", "-q", "other"])
        let text = try scratch.git(Self.arguments)
        let entries = try #require(UndoIndexListing.parse(Data(text.utf8)))
        #expect(entries.map(\.stage) == [1, 2, 3])
        #expect(entries == OldIndexListing.parse(Data(text.utf8)))
    }

    @Test("a name that is not UTF-8 reads as before")
    func brokenName() throws {
        let listing = Self.listing(path: Array("a".utf8) + [0xFF, 0xC3] + Array("b".utf8))
        let entries = try #require(UndoIndexListing.parse(listing))
        #expect(entries == OldIndexListing.parse(listing))
    }

    /// A listing with a byte lost, cut or changed is refused, or it is read
    /// as the old reader read it: never as something else.
    @Test("a damaged listing never reads as something else")
    func damagedListing() {
        let whole = [UInt8](Self.listing(path: Array("d/f.txt".utf8)) + Self.listing(path: Array("g".utf8)))
        for index in whole.indices {
            let cut = Data(whole[..<index])
            #expect(UndoIndexListing.parse(cut).map { $0 == OldIndexListing.parse(cut) } ?? true, "cut \(index)")
            var lost = whole
            lost.remove(at: index)
            var listings = [lost]
            for byte in [0, 0x09, 0x0A, 0x20, 0x2D, 0x39, 0x3A, 0x66, 0xFF] as [UInt8] {
                var changed = whole
                changed[index] = byte
                listings.append(changed)
            }
            for listing in listings {
                guard let read = UndoIndexListing.parse(Data(listing)) else { continue }
                #expect(read == OldIndexListing.parse(Data(listing)), "byte \(index)")
            }
        }
        #expect(UndoIndexListing.parse(Data(whole))?.count == 2)
        #expect(UndoIndexListing.parse(Data()) == [])
    }

    @Test("a number past 32 bits is refused")
    func numberTooLarge() {
        #expect(UndoIndexListing.parse(Self.listing(path: [0x61], size: "4294967295"))?.first?.size == .max)
        #expect(UndoIndexListing.parse(Self.listing(path: [0x61], size: "4294967296")) == nil)
    }

    static func listing(path: [UInt8], size: String = "12") -> Data {
        Data("100644 \(String(repeating: "a", count: 40)) 0\t".utf8) + Data(path) + Data([0])
            + Data(
                "  ctime: 1:2\n  mtime: 1700000000:500\n  dev: 1\tino: 2\n  uid: 0\tgid: 0\n  size: \(size)\tflags: 20000000\n"
                    .utf8)
    }
}

/// How git is run for a copy: what a one-file restore costs in runs, and
/// what a run leaves open.
@Suite("Running git for a copy", .enabled(if: hasGit))
struct UndoGitRunTests {
    @Test("a one-file restore checks the repository once and asks git for its position once")
    func runsPerRestore() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeRepo()
        try scratch.write("repo/a.txt", "one\nunsaved\n")
        let log = scratch.path("runs")
        try scratch.write("git", "#!/bin/sh\necho \"$*\" >> '\(log)'\nexec /usr/bin/git \"$@\"\n", mode: 0o755)
        let kept = UndoKeeper.keep(
            request(.gitPathspecs(["a.txt"], source: nil), cwd: scratch.path("repo")), in: scratch.store,
            git: URL(fileURLWithPath: scratch.path("git")))
        #expect(UndoKeeper.keptWholly(kept), "\(kept.notes)")
        #expect(kept.kind == .git)
        let runs = try #require(scratch.read("runs")).split(separator: "\n")
        #expect(runs.count { $0.hasSuffix("config --list --name-only") } == 1)
        #expect(runs.count { $0.contains(" rev-parse ") } == 2)
        #expect(runs.count == 11, "\(runs.joined(separator: "\n"))")
    }

    #if os(Linux)
    @Test("a run with input leaves no descriptor open")
    func inputDescriptorsClose() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeRepo()
        let runner = UndoGit(
            executable: URL(fileURLWithPath: "/usr/bin/git"), repository: scratch.path("repo"), deadline: .now + .seconds(60))
        for _ in 0..<40 {
            #expect(try runner.run(["hash-object", "--stdin"], input: Data("x".utf8)).status == 0)
        }
        // Other tests of this process may be in a run of their own.
        let open = try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").count { name in
            (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/" + name))?.contains(".in (deleted)") == true
        }
        #expect(open < 20)
    }
    #endif
}

/// `UndoIndexListing` as it was before it read bytes.
private enum OldIndexListing {
    static func parse(_ data: Data) -> [UndoIndexEntry]? {
        let bytes = [UInt8](data)
        var entries: [UndoIndexEntry] = []
        var index = 0
        while index < bytes.count {
            guard let end = bytes[index...].firstIndex(of: 0) else { return nil }
            let header = String(decoding: bytes[index..<end], as: UTF8.self)
            index = end + 1
            var lines: [String] = []
            while lines.count < 5 {
                guard let newline = bytes[index...].firstIndex(of: 0x0A) else { return nil }
                lines.append(String(decoding: bytes[index..<newline], as: UTF8.self))
                index = newline + 1
            }
            guard let entry = entry(header: header, debug: lines) else { return nil }
            entries.append(entry)
        }
        return entries
    }

    private static func entry(header: String, debug: [String]) -> UndoIndexEntry? {
        guard let tab = header.firstIndex(of: "\t") else { return nil }
        let fields = header[..<tab].split(separator: " ")
        let path = String(header[header.index(after: tab)...])
        guard fields.count == 3, let stage = Int(fields[2]), path.isEmpty == false else { return nil }
        var mtime: (UInt32, UInt32)?
        var size: UInt32?
        var flags: UInt32?
        for line in debug {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("mtime: ") {
                let parts = trimmed.dropFirst("mtime: ".count).split(separator: ":")
                if parts.count == 2, let seconds = UInt32(parts[0]), let nanoseconds = UInt32(parts[1]) {
                    mtime = (seconds, nanoseconds)
                }
            } else if trimmed.hasPrefix("size: ") {
                for pair in trimmed.split(separator: "\t") {
                    let kv = pair.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    guard kv.count == 2 else { continue }
                    if kv[0] == "size" { size = UInt32(kv[1]) }
                    if kv[0] == "flags" { flags = UInt32(kv[1], radix: 16) }
                }
            }
        }
        guard let mtime, let size, let flags else { return nil }
        return UndoIndexEntry(
            mode: String(fields[0]), object: String(fields[1]), stage: stage, path: path,
            mtimeSeconds: mtime.0, mtimeNanoseconds: mtime.1, size: size, flags: flags)
    }
}
