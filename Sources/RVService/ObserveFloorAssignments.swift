import Foundation

extension ObserveFloor {
    /// How often each value stands as a plain assignment no later text
    /// reads (`R=~/.local/bin/rv; … ~/…/rv status`), summed over `views`.
    /// The literal resolver already wrote each use of `$R` out as the value
    /// itself, so those uses are read where they stand and the assignment
    /// names no file of its own. A name still read as `$R` or `${R…}`, or an
    /// assignment that prefixes a command (`R=x cmd` hands it to `cmd`), is
    /// not counted; a view that could reach a value some other way (`${!n}`,
    /// zsh `${(P)n}`, `eval`, `export`, `declare -n`, `set -a`, sourcing)
    /// leaves the whole count empty.
    static func valuesOnlyAssigned(_ views: [String]) -> [String: Int] {
        guard let assignment, let indirect else { return [:] }
        var assigned: [String: Int] = [:]
        for view in views {
            let range = NSRange(view.startIndex..., in: view)
            if indirect.firstMatch(in: view, range: range) != nil { return [:] }
            for match in assignment.matches(in: view, range: range) {
                guard let name = Range(match.range(at: 1), in: view),
                      let value = Range(match.range(at: 2), in: view)
                else { continue }
                if views.contains(where: { reads(String(view[name]), in: $0) }) { continue }
                assigned[String(view[value]), default: 0] += 1
            }
        }
        return assigned
    }

    /// Whether `text` reads `name` as `$name` or `${name…}`.
    private static func reads(_ name: String, in text: String) -> Bool {
        var rest = text[...]
        while let dollar = rest.firstIndex(of: "$") {
            var after = rest[rest.index(after: dollar)...]
            if after.first == "{" { after = after.dropFirst() }
            if after.hasPrefix(name) {
                let next = after.dropFirst(name.count).first
                if next.map({ $0 == "_" || $0.isLetter || $0.isNumber }) != true { return true }
            }
            rest = rest[rest.index(after: dollar)...]
        }
        return false
    }

    // swallow: a constant pattern; when it does not compile, no value is set aside.
    private static let assignment: NSRegularExpression? = (try? NSRegularExpression(
        pattern: #"(?:^|[;&|({\n])[ \t]*([A-Za-z_][A-Za-z0-9_]*)=([^\s;&|(){}<>'"`$\\=,]+)(?=[ \t]*(?:$|[;&|)}\n]))"#,
        options: [.anchorsMatchLines]))

    // swallow: a constant pattern; when it does not compile, no value is set aside.
    private static let indirect: NSRegularExpression? = (try? NSRegularExpression(
        pattern: #"\$\{[!(]|(?:^|[^A-Za-z0-9_.-])(?:eval|export|declare|typeset|readonly|local|source|set[ \t]+-[A-Za-z]*a|allexport)(?![A-Za-z0-9_-])|(?:^|[;&|({\n])[ \t]*\.[ \t]"#,
        options: [.anchorsMatchLines]))
}
