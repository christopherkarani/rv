import Foundation
import Testing
@testable import RVDomain

/// The last name in a path and its folder, also where Foundation traps.
struct PathNameTests {
    @Test(arguments: [
        ("", "", ""), ("/", "/", "/"), ("//", "/", "/"), ("a", "a", ""), ("a/", "a", ""),
        ("/a", "a", "/"), ("/a/b", "b", "/a"), ("/a/b//", "b", "/a"), ("/a//b", "b", "/a"),
        ("//a", "a", "/"), ("é", "é", ""), ("a/é/", "é", "a"),
        // Foundation on Linux traps on these.
        ("//é", "é", "/"), ("a//é", "é", "a"), ("//😀", "😀", "/"), ("é//日", "日", "é"),
        // A mark that joins the slash into one character is still a name.
        ("/a/\u{301}", "\u{301}", "/a"),
    ])
    func namesAndFolders(_ path: String, _ last: String, _ folder: String) {
        #expect(PathName.last(path) == last)
        #expect(PathName.folder(path) == folder)
    }

    /// Every absolute path of up to six of these pieces that Foundation
    /// can read. (Its folder also traps on a name of one character.)
    @Test func agreesWithFoundation() {
        let pieces = ["/", "a", "é", ".", "b c"]
        var paths = ["/"]
        for _ in 0..<5 {
            paths = paths.flatMap { path in pieces.map { path + $0 } }
            for path in paths where path.contains("//") == false {
                #expect(PathName.last(path) == (path as NSString).lastPathComponent, "\(path)")
                #expect(PathName.folder(path) == (path as NSString).deletingLastPathComponent, "\(path)")
            }
        }
    }
}
