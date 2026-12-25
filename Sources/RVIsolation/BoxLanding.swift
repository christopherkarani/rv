#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The end of a box: its work lands in the project and the box closes, with
/// no question (approved 19 Dec 2026, "the box ends when the agent does").
/// `rv undo` takes a landing back: before anything lands, the project's own
/// copy of every file the box changed or removed is kept in rv's trash with
/// a manifest (``BoxLandingUndo``).
///
/// The one thing that never lands without a yes is a file that would run
/// code on the Mac later (``BoxRunOnMac``): at a terminal rv asks once,
/// anywhere else it stays in rv's trash.
///
/// The CLI runs this when its agent exits; the workspace host runs it on
/// its own when the last agent is gone and nobody else came to land
/// (a closed window, a crash). One landing at a time on a Mac
/// (``BoxLandingLock``).
public struct BoxLandingMachine {
    /// The box's two trees, when it started, and what rv recorded then.
    public var source: BoxHomecomingSource
    /// The project path, where the box volume is mounted.
    public var boxRoot: String
    public var trash: BoxTrash
    public var log: BoxLandingLog
    /// The agent whose exit ends the box, when known.
    public var agent: String?
    public var by: BoxLandingRecord.Ender
    public var now: () -> Date
    /// Agents still working in the box. Nothing lands while any are.
    public var stillRunning: () -> Int
    /// The files that would run on the Mac, asked about once; returns the
    /// ones let in. The host lets none in.
    public var letIn: ([BoxRunOnMac.Hold]) -> Set<String>
    /// Each step as it starts, for the CLI's live rows.
    public var step: (BoxLanding.Step) -> Void
    /// Closes the box: publish, then detach. Nil when it closed.
    public var close: () -> BoxLanding.CloseRefusal?

    public init(
        source: BoxHomecomingSource, boxRoot: String, trash: BoxTrash, log: BoxLandingLog, agent: String?,
        by: BoxLandingRecord.Ender, now: @escaping () -> Date, stillRunning: @escaping () -> Int,
        letIn: @escaping ([BoxRunOnMac.Hold]) -> Set<String>, step: @escaping (BoxLanding.Step) -> Void = { _ in },
        close: @escaping () -> BoxLanding.CloseRefusal?
    ) {
        self.source = source
        self.boxRoot = boxRoot
        self.trash = trash
        self.log = log
        self.agent = agent
        self.by = by
        self.now = now
        self.stillRunning = stillRunning
        self.letIn = letIn
        self.step = step
        self.close = close
    }
}

public enum BoxLanding {
    public enum Step: Equatable, Sendable {
        /// Copying the project's own versions aside and the box's in.
        case bringingHome(files: Int, added: Int, removed: Int)
        /// Publishing and closing the box.
        case closing
    }

    public struct CloseRefusal: Equatable, Sendable {
        public var reason: String
        /// Where the host kept the box's work, when it did.
        public var retainedImage: String?

        public init(reason: String, retainedImage: String?) {
            self.reason = reason
            self.retainedImage = retainedImage
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// The box closed; `record` says what landed.
        case landed(BoxLandingRecord, review: BoxReview)
        /// `count` agents still work in the box. Nothing changed, unless one
        /// started late: then `trash` holds what the landing set aside.
        case stillRunning(Int, trash: BoxTrashEntry?)
        /// A path turned from a file into a folder (or back): nothing lands
        /// until it turns back.
        case blocked([String])
        /// Names replaced outside the box since it started (an app that
        /// saves by renaming): publish would refuse them. `trash` holds what
        /// was set aside when it was found after the copy.
        case replaced([String], trash: BoxTrashEntry?)
        /// Another landing is running on this Mac.
        case busy
        case unreadable(String, trash: BoxTrashEntry?)
        case tooLarge
        /// The box is not the recorded volume, or the saved tree moved.
        case notTheBox
        /// A copy failed; the box is still open. `trash` holds what was set aside.
        case applyFailed(path: String, trash: BoxTrashEntry?)
        /// You edited these outside the box while it landed: it stays open.
        case editedWhileLanding([String], trash: BoxTrashEntry?)
        case closeRefused(CloseRefusal, trash: BoxTrashEntry?)
    }

    /// How long a landing waits for another one on this Mac to finish.
    public static let lockWait: TimeInterval = 30

    public static func run(_ machine: BoxLandingMachine) -> Outcome {
        guard let lock = BoxLandingLock.acquire(in: machine.log.directory, waiting: lockWait) else { return .busy }
        defer { lock.release() }
        let running = machine.stillRunning()
        if running > 0 { return .stillRunning(running, trash: nil) }
        guard machine.source.rootsMatch(boxRoot: machine.boxRoot) else { return .notTheBox }
        // An agent counts as gone before the host has its work in the box
        // volume: the scan waits for that, and takes an archive nobody came
        // for (an agent that ended after its run stepped away, a host that
        // died). Work that came in behind the scan would land with no
        // question about what runs on the Mac, and no way back.
        guard BoxVMHomecoming.finish(
            configDirectory: machine.log.directory, project: machine.source.project, boxRoot: machine.boxRoot)
        else { return .busy }
        let review: BoxReview
        switch scan(machine) {
        case .stop(let outcome): return outcome
        case .review(let value): review = value
        }
        if review.blocked.isEmpty == false { return .blocked(review.blocked) }
        if review.replaced.isEmpty == false { return .replaced(review.replaced, trash: nil) }
        let split = BoxRunOnMac.separate(review, savedRoot: machine.source.savedRoot, boxRoot: machine.boxRoot)
        let letIn = split.holds.isEmpty ? [] : machine.letIn(split.holds)
        let held = split.holds.map(\.relative).filter { letIn.contains($0) == false }
        let choice: BoxHomeChoice = held.isEmpty
            ? .keepAll : .keep(Set(split.review.items.map(\.id)).subtracting(held))
        let landing = BoxLandingManifest.of(split.review, choice: choice)
        machine.step(.bringingHome(files: landing.files, added: landing.lines.added, removed: landing.lines.removed))
        guard case .success(let yoursBefore) = BoxHomecomingScan.state(machine.source.savedRoot) else {
            return .unreadable(machine.source.savedRoot, trash: nil)
        }
        let now = machine.now()
        let undo = landing.isEmpty ? nil : keepBefore(landing, machine: machine, now: now)
        if landing.isEmpty == false, undo == nil {
            return .applyFailed(path: landing.restored.first ?? landing.added.first ?? "", trash: nil)
        }
        let plan = BoxHomecoming.plan(split.review, choice: choice)
        let trash: BoxTrashEntry?
        switch BoxHomecomingApply.apply(
            plan, savedRoot: machine.source.savedRoot, boxRoot: machine.boxRoot,
            project: machine.source.project, trash: machine.trash, now: now)
        {
        case .failed(let path, let entry):
            return .applyFailed(path: path, trash: entry)
        case .applied(let entry):
            trash = entry
        }
        // The last look before publish: an agent started since, or a name
        // replaced or edited outside the box, keeps it open.
        let late = machine.stillRunning()
        if late > 0 { return .stillRunning(late, trash: trash) }
        if let snapshot = machine.source.snapshot,
            case .success(let names) = BoxHomecomingScan.replaced(savedRoot: machine.source.savedRoot, snapshot: snapshot),
            names.isEmpty == false
        {
            return .replaced(names, trash: trash)
        }
        guard case .success(let yoursNow) = BoxHomecomingScan.state(machine.source.savedRoot) else {
            return .unreadable(machine.source.savedRoot, trash: trash)
        }
        let edited = yoursNow.changed(since: yoursBefore)
        if edited.isEmpty == false { return .editedWhileLanding(edited, trash: trash) }
        machine.step(.closing)
        if let refused = machine.close() { return .closeRefused(refused, trash: trash) }
        // The Mac now holds what the box ends with: its next boot starts
        // from the Mac's side for every name (BoxLandedSettle). Not when an
        // agent's work never left the VM: its next start must keep that.
        BoxVMHomecoming.markLanded(configDirectory: machine.log.directory, project: machine.source.project)
        let leftInBox = BoxVMHomecoming.isOutstanding(
            configDirectory: machine.log.directory, project: machine.source.project)
        var record = BoxLandingRecord(
            project: machine.source.project, agent: machine.agent, startedAt: review.startedAt,
            landedAt: machine.now(), files: landing.files, linesAdded: landing.lines.added,
            linesRemoved: landing.lines.removed, by: machine.by, undo: undo?.path,
            held: held.sorted(), heldIn: held.isEmpty ? nil : trash?.path,
            yours: split.review.yours.filter { $0.kind == .bothKept }.map(\.relative).sorted(),
            seen: machine.by == .you)
        if leftInBox { record.leftInBox = true }
        if review.checkouts.isEmpty == false { record.checkouts = review.checkouts }
        machine.log.append(record)
        return .landed(record, review: split.review)
    }

    private enum Scanned {
        case review(BoxReview)
        case stop(Outcome)
    }

    private static func scan(_ machine: BoxLandingMachine) -> Scanned {
        switch BoxHomecomingScan.review(
            savedRoot: machine.source.savedRoot, boxRoot: machine.boxRoot,
            startedAt: machine.source.startedAt, snapshot: machine.source.snapshot)
        {
        case .failure(.unreadable(let path)): return .stop(.unreadable(path, trash: nil))
        case .failure(.tooLarge): return .stop(.tooLarge)
        case .success(let review): return .review(review)
        }
    }

    /// Keeps the project's own copy of every file the landing replaces or
    /// removes, and the manifest `rv undo` reads, in a new trash entry.
    /// Nil when any copy failed: then nothing lands.
    static func keepBefore(_ landing: BoxLandingManifest, machine: BoxLandingMachine, now: Date) -> BoxTrashEntry? {
        guard case .success(let entry) = machine.trash.makeEntry(from: machine.source.project, now: now) else {
            return nil
        }
        let before = entry.path + "/" + BoxLandingManifest.beforeFolder
        guard mkdir(before, 0o700) == 0 else {
            try? FileManager.default.removeItem(atPath: entry.path)
            return nil
        }
        for relative in landing.restored {
            guard BoxHomecomingApply.copy(
                relative, from: machine.source.savedRoot, to: before, as: relative, folders: .private, replacing: false)
            else {
                try? FileManager.default.removeItem(atPath: entry.path)
                return nil
            }
        }
        guard landing.write(into: entry.path) else {
            try? FileManager.default.removeItem(atPath: entry.path)
            return nil
        }
        return entry
    }
}

/// What a landing brings and what `rv undo` needs to take it back, kept as
/// `landing.json` in the landing's trash entry.
public struct BoxLandingManifest: Codable, Equatable, Sendable {
    /// Files and links the landing adds: undo moves them to the trash.
    public var added: [String]
    /// Folders the landing adds: undo removes them once empty.
    public var addedFolders: [String]
    /// Files and links it replaces or removes: their project copies are in
    /// `before/`, and undo puts them back.
    public var restored: [String]
    public var files: Int
    public var lines: BoxLineCount

    static let fileName = "landing.json"
    static let beforeFolder = "before"

    var isEmpty: Bool { added.isEmpty && addedFolders.isEmpty && restored.isEmpty }

    /// The changes `choice` lands, and the box versions placed beside yours.
    static func of(_ review: BoxReview, choice: BoxHomeChoice) -> BoxLandingManifest {
        var added: [String] = []
        var folders: [String] = []
        var restored: [String] = []
        var lines = BoxLineCount.zero
        var files = 0
        for item in review.items where BoxHomecoming.keeps(item, choice) {
            files += item.fileCount
            lines = lines + (item.lines ?? .zero)
            for change in item.changes {
                switch (change.kind, change.isFolder) {
                case (.added, true): folders.append(change.relative)
                case (.added, false): added.append(change.relative)
                case (.changed, false), (.removed, false): restored.append(change.relative)
                default: break
                }
            }
        }
        for change in review.yours where change.kind == .bothKept {
            if let beside = change.beside { added.append(beside) }
        }
        return BoxLandingManifest(
            added: added.sorted(), addedFolders: folders.sorted(), restored: restored.sorted(), files: files,
            lines: lines)
    }

    func write(into entry: String) -> Bool {
        guard let data = try? JSONEncoder.landing.encode(self) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: entry).appendingPathComponent(Self.fileName),
                                options: .withoutOverwriting)) != nil
    }

    static func read(entry: String) -> BoxLandingManifest? {
        let url = URL(fileURLWithPath: entry).appendingPathComponent(fileName)
        guard let data = BoxFileRead.contents(url.path, limit: 64 << 20) else { return nil }
        return try? JSONDecoder.landing.decode(BoxLandingManifest.self, from: data)
    }
}

extension BoxLineCount: Codable {
    enum CodingKeys: String, CodingKey { case added, removed }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(added: try container.decode(Int.self, forKey: .added), removed: try container.decode(Int.self, forKey: .removed))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(added, forKey: .added)
        try container.encode(removed, forKey: .removed)
    }
}

/// One landing, as `rv`, `rv undo` and the receipt read it.
public struct BoxLandingRecord: Codable, Equatable, Sendable {
    /// Who ended the box.
    public enum Ender: String, Codable, Sendable {
        /// The agent's own terminal, or `rv box done`.
        case you
        /// rv's box host on its own, with nobody at the box (a closed window).
        case rv
    }

    public var project: String
    public var agent: String?
    public var startedAt: Date
    public var landedAt: Date
    public var files: Int
    public var linesAdded: Int
    public var linesRemoved: Int
    public var by: Ender
    /// The trash entry `rv undo` reads; nil when nothing landed.
    public var undo: String?
    /// Files that would run on the Mac and were kept out, in `heldIn`.
    public var held: [String]
    public var heldIn: String?
    /// Files you changed too: yours stayed, the box's sits beside.
    public var yours: [String]
    /// Bare `rv` told you about it (a landing you watched is seen).
    public var seen: Bool
    public var undone: Bool = false
    /// Set when rv could not end the box on its own: why. The box is still
    /// open and nothing landed.
    public var stuck: String? = nil
    /// True when the last agents' edits did not all leave the VM (a failed
    /// or missing export): `files` counts what came home, the rest is still
    /// in the box and its next start keeps it.
    public var leftInBox: Bool? = nil
    /// Git worktrees the agent made inside the project: their commits land
    /// with `.git`, their uncommitted files stay in the box.
    public var checkouts: [String]? = nil

    public init(
        project: String, agent: String?, startedAt: Date, landedAt: Date, files: Int, linesAdded: Int,
        linesRemoved: Int, by: Ender, undo: String?, held: [String], heldIn: String?, yours: [String], seen: Bool,
        undone: Bool = false
    ) {
        self.project = project
        self.agent = agent
        // Whole milliseconds, so a record read back from the log equals it.
        self.startedAt = Self.milliseconds(startedAt)
        self.landedAt = Self.milliseconds(landedAt)
        self.files = files
        self.linesAdded = linesAdded
        self.linesRemoved = linesRemoved
        self.by = by
        self.undo = undo
        self.held = held
        self.heldIn = heldIn
        self.yours = yours
        self.seen = seen
        self.undone = undone
    }
}

extension BoxLandingRecord {
    static func milliseconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
    }
}

/// `<rv config>/box-landings.jsonl`: one record per landing, newest last,
/// kept for ``keepDays`` (as long as the trash keeps what undo needs).
public struct BoxLandingLog: Sendable {
    public let url: URL
    public static let keepDays = BoxTidy.trashDays

    public init(configDirectory: URL) {
        url = configDirectory.appendingPathComponent("box-landings.jsonl", isDirectory: false)
    }

    var directory: URL { url.deletingLastPathComponent() }

    public func records() -> [BoxLandingRecord] {
        guard let data = BoxFileRead.contents(url.path, limit: 8 << 20) else { return [] }
        return data.split(separator: UInt8(ascii: "\n")).compactMap {
            try? JSONDecoder.landing.decode(BoxLandingRecord.self, from: Data($0))
        }
    }

    /// A landing clears the "needs you" records of its project.
    public func append(_ record: BoxLandingRecord) {
        rewrite { records in
            if record.stuck == nil { records.removeAll { $0.project == record.project && $0.stuck != nil } }
            records.append(record)
        }
    }

    /// Marks every landing bare `rv` just told you about as seen.
    public func markSeen(_ shown: [BoxLandingRecord]) {
        rewrite { records in
            for index in records.indices where shown.contains(records[index]) { records[index].seen = true }
        }
    }

    public func markUndone(_ record: BoxLandingRecord) {
        rewrite { records in
            // The landing's own trash entry names it.
            for index in records.indices where records[index].project == record.project && records[index].undo == record.undo {
                records[index].undone = true
            }
        }
    }

    /// Landings rv did on its own that you haven't heard about yet.
    public func unseen(now: Date) -> [BoxLandingRecord] {
        records().filter { $0.seen == false && $0.landedAt > now.addingTimeInterval(-Double(Self.keepDays) * 86_400) }
    }

    /// The newest landing in `project` that undo can still take back.
    public func latest(in project: String, now: Date) -> BoxLandingRecord? {
        records().last {
            $0.project == project && $0.undone == false && $0.undo != nil
                && $0.landedAt > now.addingTimeInterval(-Double(Self.keepDays) * 86_400)
        }
    }

    /// Read, change, write back through a new file renamed over the old.
    /// Old records past ``keepDays`` go. Under a lock of its own: bare `rv`
    /// and `rv undo` write here with no landing lock, and a landing holds
    /// that one while it appends. It is held for this file alone, so a wait
    /// that runs out means it can't be opened, and the record still counts.
    private func rewrite(_ change: (inout [BoxLandingRecord]) -> Void) {
        let lock = BoxLandingLock.acquire(in: directory, named: "box-landings.lock", waiting: BoxLanding.lockWait)
        defer { lock?.release() }
        var all = records()
        change(&all)
        let cutoff = Date().addingTimeInterval(-Double(Self.keepDays) * 86_400)
        all = all.filter { $0.landedAt > cutoff }
        var data = Data()
        for record in all {
            guard let line = try? JSONEncoder.landing.encode(record) else { continue }
            data.append(line)
            data.append(UInt8(ascii: "\n"))
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent(".box-landings-\(UUID().uuidString)")
        guard (try? data.write(to: temporary, options: .withoutOverwriting)) != nil else { return }
        _ = chmod(temporary.path, 0o600)
        if rename(temporary.path, url.path) != 0 { unlink(temporary.path) }
    }
}

/// One landing at a time on this Mac: an exclusive `flock` on
/// `<rv config>/box-landing.lock`, waited for with a deadline. The landing
/// log and each box's way home take one of their own (`named`).
struct BoxLandingLock {
    private let descriptor: Int32

    static func acquire(
        in directory: URL, named name: String = "box-landing.lock", waiting: TimeInterval
    ) -> BoxLandingLock? {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent(name).path
        let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        let deadline = Date().addingTimeInterval(waiting)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else {
                close(descriptor)
                return nil
            }
            usleep(100_000)
        }
        return BoxLandingLock(descriptor: descriptor)
    }

    func release() {
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

extension JSONEncoder {
    static var landing: JSONEncoder {
        let encoder = JSONEncoder()
        // Seconds, not ISO 8601: a record read back equals the one written.
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var landing: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
