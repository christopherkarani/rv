/// What a program rv cannot read whole may change in the project it starts
/// in, as far as its text shows (`UnreadWriteScan` reads it, the undo copy
/// kept before it runs follows it). Git keeps no trace of an ignored file,
/// so the copy has to know which ones the program can get at.
public enum UnreadWrites: Sendable, Equatable {
    /// Nothing in its text writes or starts a program that could.
    case nothing
    /// Every write names its file: paths or globs from the repository's
    /// root (`data/*.db`), sorted.
    case paths([String])
    /// It writes, or may, where the text does not say. `named` holds the
    /// `rebuilt` folders its text mentions.
    case anywhere(named: [String])

    /// What either of two readings of one program may change.
    public func joined(with other: UnreadWrites) -> UnreadWrites {
        switch (self, other) {
        case (.nothing, let writes), (let writes, .nothing): writes
        case (.paths(let a), .paths(let b)): .paths(Set(a + b).sorted())
        case (.anywhere(let a), .anywhere(let b)): .anywhere(named: Set(a + b).sorted())
        case (.anywhere, .paths): self
        case (.paths, .anywhere): other
        }
    }

    /// Ignored folders a tool fills again by itself (installed packages,
    /// build output, caches). A copy leaves them out, so they hold no work
    /// a program is promised to bring back, unless it names them.
    /// `target` counts only where it carries a `CACHEDIR.TAG`.
    public static let rebuilt: Set<String> = [
        "node_modules", ".build", "DerivedData", "Pods", ".gradle", ".next", ".nuxt", ".turbo", ".parcel-cache",
        ".venv", "venv", ".tox", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", "target",
    ]
}

/// Where a command rv cannot read starts, and the repository its unsaved
/// work is copied from.
public struct UnreadProject: Sendable, Equatable {
    /// The repository's root, in each spelling a path may use for it
    /// (`/tmp/x` and `/private/tmp/x`), without a trailing slash.
    public let roots: [String]
    /// The folder the command starts in, as components from the root.
    public let folder: [String]

    public init(roots: [String], folder: [String]) {
        self.roots = roots
        self.folder = folder
    }
}
