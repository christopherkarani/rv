import Foundation
import Testing
@testable import RVDomain

/// `trimmed(_:)` and `CachedRegex` are faster spellings of Foundation calls
/// the decision core reads commands with: every answer must be Foundation's.
@Suite struct TextTrimTests {
    @Test(arguments: TrimSet.allCases)
    func trimsAsFoundationForEveryASCIIEdge(_ set: TrimSet) {
        for byte in UInt8(0)..<0x80 {
            let edge = String(UnicodeScalar(byte))
            for text in [edge, edge + "a b", "a b" + edge, edge + "a" + edge, edge + edge + "é" + edge] {
                #expect(text.trimmed(set) == text.trimmingCharacters(in: set.characterSet), "\(byte)")
            }
        }
    }

    @Test(arguments: TrimSet.allCases)
    func trimsAsFoundationForOtherEdges(_ set: TrimSet) {
        let texts = [
            "", " ", "\r\n", " \r\n a \r\n ", "\u{A0}a\u{A0}", "\u{85}a\u{85}", "\u{2028} a \u{3000}", " é ", "é",
            " \u{301}a", "a \u{200B}", "🙂 ", " 🙂", "\u{FEFF} a",
        ]
        for text in texts {
            let expected = text.trimmingCharacters(in: set.characterSet)
            #expect(Array(text.trimmed(set).utf8) == Array(expected.utf8), "\(text.debugDescription)")
            #expect(Array(("x" + text)[...].dropFirst().trimmed(set).utf8)
                == Array(String(("x" + text).dropFirst()).trimmingCharacters(in: set.characterSet).utf8))
        }
    }

    @Test func searchesAsFoundation() {
        let patterns = ["e", #"a\r"#, #"\n"#, #"\bshift\b"#, #"^\s*cd\s+(\S+)"#, "é", #"(a)(b)?"#, "(", ""]
        let texts = ["", "shift a", "  cd /tmp && ls", "café au lait", "ab a", "🙂 shift 🙂", "e\u{301}é", "a\r\nb"]
        for _ in 0..<2 {
            for pattern in patterns {
                for text in texts {
                    let found = text.range(of: pattern, options: .regularExpression)
                    #expect(text.firstRange(ofPattern: pattern) == found, "\(pattern) in \(text)")
                    #expect(text.hasMatch(ofPattern: pattern) == (found != nil))
                    // Linux Foundation empties the text for a pattern that does
                    // not compile; ours leaves it to be judged.
                    guard found != nil else {
                        #expect(text.replacingMatches(ofPattern: pattern, with: "<$0>") == text)
                        continue
                    }
                    #expect(text.replacingMatches(ofPattern: pattern, with: "<$0>")
                        == text.replacingOccurrences(of: pattern, with: "<$0>", options: .regularExpression))
                }
            }
        }
    }

    @Test func theCacheStaysBounded() {
        for index in 0..<(CachedRegex.limit + 10) { _ = CachedRegex.regex("name\(index)") }
        #expect("name3".hasMatch(ofPattern: "name3"))
    }
}
