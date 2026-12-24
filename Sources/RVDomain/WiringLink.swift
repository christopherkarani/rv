/// A link on disk that gives rv's wiring, or a folder around it, a second
/// path (`RVWiringPaths`).
public struct WiringLink: Sendable, Equatable, Codable {
    /// The second path: `/home/me/app/cl`, a link to `~/.claude`.
    public var path: String
    /// Where it leads: `/home/me/.claude`.
    public var leadsTo: String
    /// The files themselves are at `path`, and `leadsTo` is the link:
    /// `~/.claude` kept in `~/dotfiles/claude`. What takes a folder around
    /// `path` away takes them along.
    public var holdsFiles: Bool

    public init(path: String, leadsTo: String, holdsFiles: Bool = false) {
        self.path = path
        self.leadsTo = leadsTo
        self.holdsFiles = holdsFiles
    }
}
