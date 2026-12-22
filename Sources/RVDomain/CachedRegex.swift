import Foundation

/// Foundation's `.regularExpression` string searches with the compiled
/// pattern kept. `range(of:options:)` compiles its pattern on every call,
/// and one command makes hundreds of those calls with the same patterns.
///
/// The answers are Foundation's: the same `NSRegularExpression`, over the
/// whole string, and a pattern that does not compile matches nothing.
package enum CachedRegex {
    /// Some patterns carry a name from the command, so the cache is bounded.
    static let limit = 512
    private static let compiled = Locked<[String: NSRegularExpression]>([:])

    /// `try? NSRegularExpression(pattern:)`, kept.
    package static func regex(_ pattern: String) -> NSRegularExpression? {
        if let kept = compiled.withLock({ $0[pattern] }) { return kept }
        // swallow: Foundation's own search answers "not found" here too.
        guard let made = try? NSRegularExpression(pattern: pattern) else { return nil }
        compiled.withLock { cache in
            if cache.count >= limit { cache.removeAll(keepingCapacity: true) }
            cache[pattern] = made
        }
        return made
    }
}

extension String {
    private var whole: NSRange { NSRange(location: 0, length: utf16.count) }

    /// `range(of: pattern, options: .regularExpression)`.
    package func firstRange(ofPattern pattern: String) -> Range<String.Index>? {
        guard let found = CachedRegex.regex(pattern)?.firstMatch(in: self, range: whole)?.range else { return nil }
        // Not `Range(_:in:)`: that is nil for a match that ends inside a
        // character ("\r" of "\r\n", a letter before its accent), and a
        // lost match here is a lost stop.
        let start = utf16.index(startIndex, offsetBy: found.location)
        return start..<utf16.index(start, offsetBy: found.length)
    }

    /// Whether `pattern` matches anywhere. Never an overload of `contains`:
    /// `words.contains(where: text.contains)` would then pick this one and
    /// read each word as a pattern.
    package func hasMatch(ofPattern pattern: String) -> Bool {
        CachedRegex.regex(pattern)?.firstMatch(in: self, range: whole) != nil
    }

    /// `replacingOccurrences(of: pattern, with: template, options: .regularExpression)`.
    package func replacingMatches(ofPattern pattern: String, with template: String) -> String {
        CachedRegex.regex(pattern)?.stringByReplacingMatches(in: self, range: whole, withTemplate: template) ?? self
    }
}
