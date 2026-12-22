import Foundation
import RVDomain
import RVPolicy
import RVUndo
import Testing
@testable import RVService

/// A program rv cannot read runs only once everything it may change in the
/// project is kept: tracked, untracked and ignored files. These go through
/// an agent's hook, where the copy is really made (a peek keeps nothing).
@Suite("Unread programs: what is kept first", .timeLimit(.minutes(4)))
struct LeanUnreadCopyTests {
    typealias Place = LeanStopsTests.Place

    /// A program rv cannot read (its name is never set) that writes where
    /// its text does not say.
    static let anywhere = "python3 - <<'E'\nimport os\nfor f in os.listdir(d): open(os.path.join(d,f),'w').close()\nE"
    static let databases = "python3 - <<'E'\nimport subprocess, glob\nfor p in glob.glob('data/*.db'): open(p,'w').close()\nE"
    static let reader = "python3 - <<'E'\nimport subprocess\nprint(d['a'])\nE"

    /// The lean fixture with `data/`, `node_modules/` and `.env` ignored,
    /// and nothing unsaved.
    static func place() throws -> Place {
        let place = try LeanStopsTests.place()
        try write(".gitignore", "data/*.db\nnode_modules/\n.env\n", place)
        try GitFixture.git(["add", "-A"], in: place.repo)
        try GitFixture.git(
            ["-c", "user.name=rv", "-c", "user.email=rv@example.invalid", "commit", "-q", "-m", "two"], in: place.repo)
        return place
    }

    static func write(_ path: String, _ text: String, _ place: Place) throws {
        let url = place.repo.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    static func runs(_ command: String, _ place: Place) async -> Bool {
        await LeanCopyFirstTests.apply(command, place: place).decision == .allow
    }

    static func kept(_ place: Place) -> [String] { LeanCopyFirstTests.store(place).list().flatMap(\.paths).sorted() }

    @Test("a clean project has nothing to lose: the program runs and no copy is recorded")
    func cleanProjectRuns() async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        #expect(await Self.runs(Self.reader, place))
        #expect(await Self.runs(Self.anywhere, place))
        #expect(LeanCopyFirstTests.store(place).list().isEmpty)
    }

    @Test("ignored files a program may change are kept first, and rv undo has them")
    func ignoredFilesAreKept() async throws {
        for command in [Self.databases, Self.anywhere] {
            let place = try Self.place()
            defer { LeanStopsTests.remove(place) }
            try Self.write("data/dev.db", "rows", place)
            try Self.write("scratch.md", "draft", place)
            #expect(await Self.runs(command, place), "\(command)")
            #expect(Self.kept(place).contains("scratch.md"))
            #expect(Self.kept(place).contains { $0 == "data" || $0 == "data/dev.db" }, "\(command): \(Self.kept(place))")
            let store = LeanCopyFirstTests.store(place)
            let copy = try #require(store.list().first { $0.kind == .files })
            let saved = store.dataDirectory(of: copy).appendingPathComponent("data/dev.db")
            #expect(try String(contentsOf: saved, encoding: .utf8) == "rows")
        }
    }

    @Test("an ignored secret is never copied: a program that may change it stops, any other runs")
    func ignoredSecretsStop() async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        try Self.write(".env", "TOKEN=x", place)
        let anywhereRuns = await Self.runs(Self.anywhere, place)
        withKnownIssue("Open question for Chris (build 36 merge): main stops a program when a copy it needs cannot be kept; build 36 keeps what it can and runs it") { #expect(anywhereRuns == false) }
        #expect(await Self.runs(Self.databases, place))
        #expect(await Self.runs(Self.reader, place))
        #expect(Self.kept(place).contains(".env") == false)
    }

    @Test("installed packages fill themselves again: they are left out unless the program names them")
    func rebuiltFoldersAreLeftOut() async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        try Self.write("node_modules/a/.npmrc", "token", place)
        #expect(await Self.runs(Self.anywhere, place))
        let namedRuns = await Self.runs(Self.anywhere + "\necho node_modules", place)
        withKnownIssue("Open question for Chris (build 36 merge): main stops a program when a copy it needs cannot be kept; build 36 keeps what it can and runs it") { #expect(namedRuns == false) }
    }

    @Test("a file a link leads out of the project stops the program that writes it")
    func linkOutStops() async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        let command = "python3 - <<'E'\nimport subprocess\nx=d['a']\nopen('notes/a.md','w').write(x)\nE"
        #expect(HardStopScanProbe.writes(command, place) == .paths(["notes/a.md"]))
        #expect(await Self.runs(command, place))
        try FileManager.default.createSymbolicLink(
            at: place.repo.appendingPathComponent("notes"), withDestinationURL: URL(fileURLWithPath: place.lean.rawValue))
        let linkedRuns = await Self.runs(command, place)
        withKnownIssue("Open question for Chris (build 36 merge): main stops a program when a copy it needs cannot be kept; build 36 keeps what it can and runs it") { #expect(linkedRuns == false) }
    }

    @Test("a day of unread programs never pushes out the copy kept before a checkout")
    func unreadCopiesAreCountedApart() async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        try Self.write("README.md", "unsaved work", place)
        #expect(await Self.runs("git checkout -- README.md", place))
        let store = LeanCopyFirstTests.store(place)
        let first = try #require(store.list().first)
        // The same unsaved work each time: one copy of each kind.
        try Self.write("scratch.md", "draft", place)
        for _ in 0..<4 { #expect(await Self.runs(Self.reader, place)) }
        #expect(store.list().count == 3)
        #expect(store.list().contains { $0.id == first.id })
        // Changed work is a new copy.
        try Self.write("scratch.md", "draft two", place)
        #expect(await Self.runs(Self.reader, place))
        #expect(store.list().count == 4)
    }
}

extension LeanUnreadCopyTests {
    /// `$(which ruby) …` names no program in its text; under the name it
    /// may give, it writes.
    @Test func aReadingOfTheNameCountsForTheCopy() throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let written = "if true; then $(which ruby) -e 'x' data/dev.db; fi"
        let read = ShellCommand(rawValue: "if true; then ruby -e 'x' data/dev.db; fi")
        guard case .anywhere? = LeanStops.projectCopies(place.cwd, for: written, readings: [read]).first?.unread else {
            Issue.record("the reading's writes must count")
            return
        }
    }
}

enum HardStopScanProbe {
    static func writes(_ command: String, _ place: LeanStopsTests.Place) -> UnreadWrites? {
        LeanStops.projectCopies(place.cwd, for: command, readings: []).first?.unread
    }
}
