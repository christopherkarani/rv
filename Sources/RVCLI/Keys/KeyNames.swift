import RVDomain
import RVIsolation
import RVSecrets
import RVTheme

/// A key name the person typed that rv does not keep: caught before
/// anything is changed, with the closest name rv does keep. "No key called
/// STRIEP_KEY. Did you mean STRIPE_KEY?" instead of a delete that did nothing.
enum KeyNames {
    /// A5: a name rv does not know is "not found".
    static let notFoundExitCode: Int32 = 2

    /// The one kept name the person most likely meant: the same name in
    /// another case, else the single closest within a typo's reach (one
    /// edit for short names, two from eight characters). Nil when none is
    /// close or two are equally close.
    static func suggestion(for typed: String, among names: [String]) -> String? {
        let folded = typed.uppercased()
        if let sameLetters = names.first(where: { $0.uppercased() == folded }) { return sameLetters }
        let reach = typed.count >= 8 ? 2 : 1
        let scored = names.map { (name: $0, distance: distance(folded, $0.uppercased())) }
            .filter { $0.distance <= reach }
        guard let best = scored.map(\.distance).min() else { return nil }
        let closest = scored.filter { $0.distance == best }
        return closest.count == 1 ? closest[0].name : nil
    }

    /// `✕ No key called X. Did you mean Y?`, or, with nothing close, the
    /// line and the command that lists what rv keeps.
    static func unknown(_ typed: String, among names: [String], list: String) -> String {
        let shown = DisplayedText.field(typed)
        if let match = suggestion(for: typed, among: names) {
            return "\(CommandVocabulary.Glyph.stopped.rawValue) No key called \(shown). Did you mean \(DisplayedText.field(match))?\n"
        }
        return "\(CommandVocabulary.Glyph.stopped.rawValue) No key called \(shown).\n"
            + "\(CommandVocabulary.Glyph.next.rawValue) \(list)\n"
    }

    /// Optimal string alignment distance: insertions, deletions,
    /// substitutions and swaps of two neighbours (`STRIEP` → `STRIPE`) each cost one.
    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard a.isEmpty == false else { return b.count }
        guard b.isEmpty == false else { return a.count }
        var table = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { table[i][0] = i }
        for j in 0...b.count { table[0][j] = j }
        for i in 1...a.count {
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var best = min(table[i - 1][j] + 1, table[i][j - 1] + 1, table[i - 1][j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    best = min(best, table[i - 2][j - 2] + 1)
                }
                table[i][j] = best
            }
        }
        return table[a.count][b.count]
    }
}

/// A word after `rv keys` that names no key rv keeps: `cloudflre`.
enum KeyTypo {
    /// What the person most likely meant, as a word `rv keys` takes: a
    /// service or a name rv keeps, else a service rv knows.
    static func meant(_ word: String, kept secrets: [SecretDefinition]) -> KeyService? {
        func closest(_ services: [KeyService]) -> KeyService? {
            var owner: [String: KeyService] = [:]
            for service in services { for name in [service.id, service.title] + service.names { owner[name.uppercased()] = service } }
            return KeyNames.suggestion(for: word, among: owner.keys.sorted()).flatMap { owner[$0] }
        }
        return closest(KeysRemoveRun.services(secrets)) ?? closest(KeyBook.services)
    }

    /// Asks `Did you mean Cloudflare?` at the person's own terminal. The
    /// word to use when they said yes.
    static func settle(
        _ word: String, kept secrets: [SecretDefinition], gate: KeysGate, ink: Ink, ask: (InkChoice) -> Int
    ) -> String? {
        guard gate == .open, let meant = meant(word, kept: secrets) else { return nil }
        let choice = InkChoice(ink: ink, question: "Did you mean \(KeysBoard.field(meant.title))?", answers: ["Yes", "no"])
        return ask(choice) == 0 ? meant.typed : nil
    }

    static func unknown(_ word: String, kept secrets: [SecretDefinition], ink: Ink) -> String {
        let why = "rv keeps no key called \(KeysBoard.field(word))"
        guard let meant = meant(word, kept: secrets) else { return ink.error(why, commands: ["rv keys"]) }
        return ink.error("\(why). Did you mean \(KeysBoard.field(meant.title))?", commands: ["rv keys \(KeysBoard.typed(meant))", "rv keys"])
    }
}
