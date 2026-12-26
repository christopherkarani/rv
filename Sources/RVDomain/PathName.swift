/// The last name in a path and the folder it is in, as `NSString`'s
/// `lastPathComponent` and `deletingLastPathComponent` read them.
///
/// Use these for a path or a word as someone wrote it. On Linux,
/// Foundation's own versions trap on a path that ends in `//` and one
/// non-ASCII character (`ls //é`), which takes the whole process down.
public enum PathName {
    /// `b` for `/a/b` and `/a/b/`; `/` for a path of slashes; empty for an
    /// empty path.
    public static func last(_ path: String) -> String {
        let name = withoutTrailingSlashes(path[...])
        guard name.isEmpty == false else { return path.isEmpty ? "" : "/" }
        guard let slash = name.utf8.lastIndex(of: slash) else { return String(name) }
        return String(name[name.utf8.index(after: slash)...])
    }

    /// `/a` for `/a/b`, `/a//b` and `/a/b/`; `/` for `/a`; empty for a
    /// name on its own.
    public static func folder(_ path: String) -> String {
        let name = withoutTrailingSlashes(path[...])
        guard name.isEmpty == false else { return path.isEmpty ? "" : "/" }
        guard let slash = name.utf8.lastIndex(of: slash) else { return "" }
        let folder = withoutTrailingSlashes(name[..<slash])
        return folder.isEmpty ? "/" : String(folder)
    }

    private static let slash = UInt8(ascii: "/")

    private static func withoutTrailingSlashes(_ path: Substring) -> Substring {
        guard let last = path.utf8.lastIndex(where: { $0 != slash }) else { return path[..<path.startIndex] }
        return path[..<path.utf8.index(after: last)]
    }
}
