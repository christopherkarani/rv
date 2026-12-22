import Foundation

/// A folder rv's own isolation tests made in /tmp for a box
/// (`rv-containment-<uuid>` or `rv-containment-<pid>-<uuid>`): never the
/// person's work. Read from the name alone and strictly, so a folder a
/// person keeps in /tmp is never taken for one.
public struct BoxOwnTestFolder: Sendable, Equatable {
    /// The test's whole tree, `/private/tmp/rv-containment-…`.
    public let root: String
    /// The test process, when the name carries it.
    public let pid: Int32?

    static let prefix = "rv-containment-"

    /// `path` is the tree itself or anything inside it.
    public init?(_ path: String) {
        guard path.contains("\0") == false, path.split(separator: "/").contains("..") == false,
            let base = ["/private/tmp/", "/tmp/"].first(where: path.hasPrefix),
            let name = path.dropFirst(base.count).split(separator: "/", omittingEmptySubsequences: false).first,
            name.hasPrefix(Self.prefix)
        else { return nil }
        let rest = String(name.dropFirst(Self.prefix.count))
        if UUID(uuidString: rest) != nil {
            pid = nil
        } else {
            guard let dash = rest.firstIndex(of: "-"), let number = Int32(rest[..<dash]), number > 0,
                UUID(uuidString: String(rest[rest.index(after: dash)...])) != nil
            else { return nil }
            pid = number
        }
        root = base + name
    }

    /// Whether `path` is the tree or inside it.
    public func holds(_ path: String) -> Bool {
        guard let other = BoxOwnTestFolder(path) else { return false }
        return Self.lastName(other.root) == Self.lastName(root)
    }

    private static func lastName(_ root: String) -> Substring {
        root.split(separator: "/").last ?? ""
    }
}
