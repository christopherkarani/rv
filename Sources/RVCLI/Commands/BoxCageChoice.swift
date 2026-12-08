import Foundation
import RVDomain
import RVIsolation

/// Box-first plan 7.7: which wall an agent launch gets when the project is
/// Mac-only. Pure; `MacOnlyProject.scan` reads the project.
///
/// Kept apart from any micro-VM preflight (plan 1.8) so the two merge
/// cleanly: this answers only "does a Mac-only project force the cage?".
struct BoxWallChoice: Equatable, Sendable {
    var wall: BoxWall
    /// One line saying why, when rv chose or doubts the wall; nil when
    /// there is nothing to say.
    var line: String?
}

extension BoxPlan {
    /// - `requested`: the wall a flag asked for, or nil.
    /// - `macOnly`: what makes the project Mac-only, or nil.
    /// - `fallback`: the wall when neither decides (the micro-VM once it
    ///   is the default, the cage today).
    ///
    /// A flag always wins. Asking for the Linux box on a Mac-only project
    /// keeps it, with one line on what won't work there.
    static func wallChoice(requested: BoxWall?, macOnly: MacOnlyProject.Evidence?, fallback: BoxWall) -> BoxWallChoice {
        let mark = CommandVocabulary.Glyph.watched.rawValue
        switch (requested, macOnly) {
        case (let wall?, let evidence?) where wall == .linux:
            return BoxWallChoice(
                wall: wall,
                line: "  \(mark) wall      linux box as asked, but \(evidence.reason): Xcode and Apple SDKs won't run in it")
        case (let wall?, _):
            return BoxWallChoice(wall: wall, line: nil)
        case (nil, _?) where fallback == .cage:
            // Nothing was overridden, so nothing to explain.
            return BoxWallChoice(wall: .cage, line: nil)
        case (nil, let evidence?):
            return BoxWallChoice(
                wall: .cage,
                line: "  \(mark) wall      cage, because \(evidence.reason): the Linux box can't run Xcode")
        case (nil, nil):
            return BoxWallChoice(wall: fallback, line: nil)
        }
    }
}
