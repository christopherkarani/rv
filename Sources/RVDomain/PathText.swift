/// Path words without Foundation's path methods. On Linux,
/// swift-corelibs-foundation 6.4 traps in `NSString.lastPathComponent`,
/// `deletingLastPathComponent` and `pathExtension` on text such as
/// `a//b…` (two slashes and a non-ASCII character) and in
/// `deletingLastPathComponent` on a bare name (`a`), so one odd word in an
/// agent's command could stop rvd. These answer as Darwin's `NSString`
/// does, in plain Swift.
public enum PathText {
    /// The last part of `path`: `b` for `a/b/`, `/` for `/`, `` for ``.
    public static func lastComponent(_ path: String) -> String {
        let trimmed = trailingSlashesTrimmed(path)
        guard trimmed != "/" else { return "/" }
        guard let slash = trimmed.lastIndex(of: "/") else { return String(trimmed) }
        return String(trimmed[trimmed.index(after: slash)...])
    }

    /// `path` without its last part: `a` for `a/b`, `/` for `/a`, `` for
    /// `a`. Repeated slashes in what is left fold to one.
    public static func deletingLastComponent(_ path: String) -> String {
        let trimmed = trailingSlashesTrimmed(path)
        guard trimmed != "/" else { return "/" }
        guard let slash = trimmed.lastIndex(of: "/") else { return "" }
        let parent = trailingSlashesTrimmed(String(trimmed[..<slash]))
        if parent.isEmpty { return path.hasPrefix("/") ? "/" : "" }
        return foldedSlashes(String(parent))
    }

    /// The extension of the last part, without its dot: `gz` for
    /// `a.tar.gz`, `` for `.zshrc` or `Makefile`.
    public static func pathExtension(_ path: String) -> String {
        let name = lastComponent(path)
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        let ext = name[name.index(after: dot)...]
        return String(ext)
    }

    private static func trailingSlashesTrimmed(_ path: String) -> Substring {
        var trimmed = Substring(path)
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
        return trimmed
    }

    private static func foldedSlashes(_ path: String) -> String {
        var out = ""
        var lastWasSlash = false
        for character in path {
            if character == "/" {
                if lastWasSlash { continue }
                lastWasSlash = true
            } else {
                lastWasSlash = false
            }
            out.append(character)
        }
        return out
    }
}
