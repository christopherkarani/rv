import Foundation
import Testing
@testable import RVDomain

/// `trimmed(_:)` is a faster spelling of a Foundation call the decision
/// core reads commands with: every answer must be Foundation's.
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
}
