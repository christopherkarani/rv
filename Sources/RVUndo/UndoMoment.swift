/// What rv kept before one command: a copy of the project's unsaved work,
/// of files in the project, of files outside it. `rv undo` puts all of
/// them back together.
public struct UndoMoment: Sendable, Equatable {
    /// Never empty, in the order they go back: git's first, which wants a
    /// project with no unsaved changes, as the files put back after it are.
    public let copies: [UndoManifest]

    /// The copy the moment is listed by.
    public var first: UndoManifest { copies[0] }

    /// The copies that go back into the project, and the one that goes
    /// back outside it.
    public var inProject: [UndoManifest] { copies.filter { $0.kind != .outside } }
    public var outside: UndoManifest? { copies.first { $0.kind == .outside } }

    /// The project something goes back into.
    public var projectRoot: String? { inProject.first { $0.kind != .skipped }?.repoRoot }

    public var isKept: Bool { copies.contains { $0.kind != .skipped } }
    public var paths: [String] { copies.flatMap(\.paths) }
    public var notes: [String] { copies.flatMap(\.notes) }

    /// What all of them hold.
    public var tally: UndoTally {
        copies.reduce(into: UndoTally()) { sum, copy in if copy.kind != .skipped { sum.add(copy.tally) } }
    }

    /// `copies`, newest first, by the command each was kept for.
    public static func all(in copies: [UndoManifest]) -> [UndoMoment] {
        var order: [String] = []
        var byCall: [String: [UndoManifest]] = [:]
        for copy in copies {
            let call = copy.call ?? copy.id
            if byCall[call] == nil { order.append(call) }
            byCall[call, default: []].append(copy)
        }
        return order.compactMap { call in
            guard let own = byCall[call] else { return nil }
            return UndoMoment(copies: UndoManifest.Kind.inTurn.flatMap { kind in own.filter { $0.kind == kind } })
        }
    }

    private init(copies: [UndoManifest]) {
        self.copies = copies
    }
}

extension UndoManifest.Kind {
    fileprivate static let inTurn: [UndoManifest.Kind] = [.git, .files, .outside, .skipped]
}
