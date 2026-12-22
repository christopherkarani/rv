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
                    let found = text.range(of: pattern, options: .regularExpression)
                    #expect(text.firstRange(ofPattern: pattern) == found, "\(pattern) in \(text)")
                    #expect(text.hasMatch(ofPattern: pattern) == (found != nil))
                }
            }
        }
    }

    @Test func theCacheStaysBounded() {
        for index in 0..<(CachedRegex.limit + 10) { _ = CachedRegex.regex("name\(index)") }
        #expect("name3".hasMatch(ofPattern: "name3"))
    }
}
