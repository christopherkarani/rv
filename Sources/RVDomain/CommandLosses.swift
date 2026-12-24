/// What a command deletes and writes over, read from its text
/// (`CommandLosses.of`): the files rv copies before it lets the command run
/// (`UndoTarget.losses`). Not a verdict: a file this misses has no copy, and
/// one it names for nothing costs a small one. The guard on rv's own hook
/// files (`WiringWrites`) starts from the same reading and does stop, so a
/// landing left out here can open that door too.
public struct CommandLosses: Sendable, Equatable {
    /// Paths a delete names: files, folders, or globs as written.
    public var deleted: [FilesystemTarget]
    /// Paths a write, a move or a link lands on.
    public var landings: [Landing]
    /// It deletes or writes over files its text doesn't place: names read
    /// from a pipe (`xargs rm`), a variable rv has no value for.
    public var unplaced: Bool
    /// What git is told to do to a working tree or a branch, each with the
    /// folder it does it in.
    public var gitRuns: [GitRun]

    public struct GitRun: Sendable, Equatable {
        public var action: GitAction
        /// Nil when the command moved somewhere its text doesn't place.
        public var folder: String?

        public init(action: GitAction, folder: String?) {
            self.action = action
            self.folder = folder
        }
    }

    public struct Landing: Sendable, Equatable {
        public var target: FilesystemTarget
        /// What is put there, as absolute paths. Where `target` is a folder
        /// each keeps its own name; one written with a trailing `/` or `/.`
        /// (kept as a trailing `/`) may put its contents there instead. None:
        /// in a folder, it may write over any file (an archive unpacked
        /// there, `find src -exec sed -i`).
        public var sources: [String]
        /// A move: its sources are gone from where they were.
        public var isMove: Bool

        public init(target: FilesystemTarget, sources: [String] = [], isMove: Bool = false) {
            self.target = target
            self.sources = sources
            self.isMove = isMove
        }
    }

    public init(
        deleted: [FilesystemTarget] = [], landings: [Landing] = [], unplaced: Bool = false, gitRuns: [GitRun] = []
    ) {
        self.deleted = deleted
        self.landings = landings
        self.unplaced = unplaced
        self.gitRuns = gitRuns
    }

    /// The files of it that are not in `folder`, by their names.
    public func outside(_ folder: String) -> CommandLosses {
        let inside = folder.hasSuffix("/") ? folder : folder + "/"
        return CommandLosses(
            deleted: deleted.filter { ($0.canonical + "/").hasPrefix(inside) == false },
            landings: landings.filter { ($0.target.canonical + "/").hasPrefix(inside) == false })
    }

    /// Whether it changes no file rv could read (`gitRuns` aside).
    public var changesNoFile: Bool { deleted.isEmpty && landings.isEmpty && unplaced == false }
}
