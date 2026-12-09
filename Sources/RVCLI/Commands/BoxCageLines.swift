import Foundation
import RVDomain
import RVIsolation

/// The cage's own start lines (box-first plan 7.3 and 7.4). Words only:
/// `BoxCommand` decides when they print.
extension BoxPlan {
    /// 7.3: the cage is mounted over the project folder, so the editor and
    /// terminal see the agent's files while the box is open. Said plainly,
    /// instead of "untouched until you say keep".
    static let cageOverProjectLine =
        "  \(CommandVocabulary.Glyph.watched.rawValue) in place  the box sits over your project folder:"
        + " your editor sees the agent's files until you keep or drop them; yours wait beside it"

    /// 7.4: the local ports the cage reaches, or nil when none listen (or
    /// the list could not be read). No trailing newline. Flagged ports (databases, debuggers,
    /// Docker or cluster control) get the watch mark and the way to keep
    /// them closed.
    static func cagePortsLine(ports: [UInt16]?) -> String? {
        guard let ports, let summary = CageLocalPorts.summary(ports: ports) else { return nil }
        let glyph = summary.flagged ? CommandVocabulary.Glyph.watched : .done
        let tail = summary.flagged ? " · \(BoxWall.linux.flag ?? "--linux") keeps them closed" : ""
        return "  \(glyph.rawValue) local     \(summary.text)\(tail)"
    }

    /// The cage's lines under the network line, in order.
    static func cageLines(ports: [UInt16]?) -> [String] {
        [cageOverProjectLine] + [cagePortsLine(ports: ports)].compactMap { $0 }
    }
}
