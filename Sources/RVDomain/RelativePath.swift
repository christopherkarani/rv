extension String {
    /// The folder a relative path's last name is in: `src` for
    /// `src/main.py`, empty for `main.py`. For paths written the way a tree
    /// walk writes them, with one slash between names and none at the end.
    ///
    /// Not `NSString.deletingLastPathComponent`: on Linux that stops the
    /// program on a name of one character (Foundation in Swift 6.4.4).
    public var folderOfRelativePath: String {
        utf8.lastIndex(of: UInt8(ascii: "/")).map { String(self[..<$0]) } ?? ""
    }
}
