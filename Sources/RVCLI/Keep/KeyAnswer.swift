import Foundation
import RVIsolation
import RVSecrets
import RVTheme

/// What a provider said of a key, in the words of every screen that asks:
/// `rv keys add`, `rv keys rotate` and an agent's first run.
struct KeyAnswer: Equatable, Sendable {
    /// Nil when rv has no way to ask this provider.
    var check: KeyCheck?
    /// `Stripe`, `Google`.
    var who: String

    /// What rv remembers of it.
    var fact: KeyFacts.Answer {
        switch check {
        case .works?: .works
        case .limited?: .limited
        case .rejected?: .rejected
        case .unsure?, .offline?, nil: .notChecked
        }
    }

    /// The line that ends `Asking Stripe`.
    func line(_ seconds: Double, ink: Ink) -> InkStepEnd {
        switch check {
        case .works?: .done("\(who) says it works", detail: Ink.worthTiming(seconds))
        case .limited?: .done("\(who) knows it; it can do some things only", detail: Ink.worthTiming(seconds))
        case .rejected?: .plain("  \(ink.warn(KeysBoard.triangle)) \(who) turned it down")
        case .offline?: .plain("  \(ink.warn(KeysBoard.triangle)) Not checked, \(who) is offline")
        case .unsure?: .plain("  \(ink.warn(KeysBoard.triangle)) Not checked  \(ink.detail("\(who) didn't say if it works"))")
        case nil: .plain("  \(ink.warn(KeysBoard.triangle)) Not checked  \(ink.detail("rv has no way to ask \(who)"))")
        }
    }

    /// Asks at `probe`, off the caller's pool: the call blocks.
    static func asking(_ probe: KeyProbe, _ value: FoundKeyValue, checker: KeyChecker) async -> KeyCheck {
        await withCheckedContinuation { done in
            Thread.detachNewThread { done.resume(returning: checker.check(probe, value)) }
        }
    }

    /// `A Stripe test key`, and ` ending p7dc` for the person's own eyes.
    static func arrived(_ phrase: String, _ value: FoundKeyValue) -> InkStepEnd {
        .done(phrase.prefix(1).uppercased() + phrase.dropFirst(), detail: KeyFacts.ending(value.bytes).map { "ending \($0)" })
    }
}
