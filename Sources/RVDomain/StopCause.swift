/// What set off a stop rv raises on its own (self-protection, the observe
/// floor), shown on the stop's `cause` line so the agent knows whether a
/// path or the command's content did it, and is not left guessing (and
/// rewording or splitting the command to find out).
public struct StopCause: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Equatable, Codable {
        /// A path rv protects: its config, state, install, hooks.
        case path
        /// Something in the command's text: an rv command, a program rv
        /// cannot read, text fed to a shell or interpreter.
        case content
    }

    public var kind: Kind
    /// Under ten words, lowercase, no trailing period.
    public var detail: String

    public init(_ kind: Kind, _ detail: String) {
        self.kind = kind
        self.detail = detail
    }

    public static func path(_ detail: String) -> StopCause { StopCause(.path, detail) }
    public static func content(_ detail: String) -> StopCause { StopCause(.content, detail) }

    /// `path · rv's install (~/.local/bin/rvd)` / `content · runs rv uninstall`.
    public var line: String { "\(kind.rawValue) · \(detail)" }
}

extension StopCause {
    /// The observe floor's content causes.
    public static let tooLong = StopCause.content("too long for rv to read in time")
    public static let unresolvedProgram = StopCause.content("its program is a variable, alias or eval rv can't resolve")
    public static let unreadableCode = StopCause.content(
        "part of it runs code rv can't read (a variable command, `| sh`, awk system())"
    )
    public static let feedsRV = StopCause.content("text it feeds a shell or interpreter touches rv")
}
