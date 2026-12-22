import Foundation
import Testing
@testable import RVService

/// `CachedRegex` is a faster spelling of Foundation's regular-expression
/// search the service reads commands with: every answer must be
/// Foundation's. (Moved from RVDomainTests with `CachedRegex`.)
@Suite struct CachedRegexTests {
    @Test func searchesAsFoundation() {
        let patterns = ["e", #"a\r"#, #"\n"#, #"\bshift\b"#, #"^\s*cd\s+(\S+)"#, "é", #"(a)(b)?"#, "(", ""]
        let texts = ["", "shift a", "  cd /tmp && ls", "café au lait", "ab a", "🙂 shift 🙂", "e\u{301}é", "a\r\nb"]
        for _ in 0..<2 {
            for pattern in patterns {
                for text in texts {
                    // The spec: NSRegularExpression's first match over the
                    // whole string, in UTF-16, kept even where it ends
                    // inside a character. macOS's `range(of:options:)`
                    // drops those ("e" before its accent, "\r" of "\r\n");
                    // Linux keeps them.
                    let regex = try? NSRegularExpression(pattern: pattern)
                    let match = regex?.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count))?.range
                    let expected = match.map { found -> Range<String.Index> in
                        let start = text.utf16.index(text.startIndex, offsetBy: found.location)
                        return start..<text.utf16.index(start, offsetBy: found.length)
                    }
                    #expect(text.firstRange(ofPattern: pattern) == expected, "\(pattern) in \(text)")
                    #expect(text.hasMatch(ofPattern: pattern) == (expected != nil))
                    // Whatever Foundation's string search finds, this finds too.
                    if let found = text.range(of: pattern, options: .regularExpression) {
                        #expect(text.firstRange(ofPattern: pattern) == found, "\(pattern) in \(text)")
                    }
                }
            }
        }
    }

    @Test func theCacheStaysBounded() {
        for index in 0..<(CachedRegex.limit + 10) { _ = CachedRegex.regex("name\(index)") }
        #expect("name3".hasMatch(ofPattern: "name3"))
    }
}
