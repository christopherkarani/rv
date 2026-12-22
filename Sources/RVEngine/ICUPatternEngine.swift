import Foundation
import RVDomain

public struct ICUCompiledPattern: @unchecked Sendable {
    let regex: NSRegularExpression
}

public struct ICUPatternEngine: PatternEngine, Sendable {
    public init() {}

    public func compile(_ pattern: String) throws(PatternCompileError) -> ICUCompiledPattern {
        do {
            let regex = try NSRegularExpression(pattern: pattern, options: [])
            return ICUCompiledPattern(regex: regex)
        } catch {
            throw PatternCompileError.invalidPattern(
                name: pattern,
                message: String(describing: error)
            )
        }
    }

    /// Patterns rv compiles again and again (one command makes hundreds of
    /// calls with the same ones, some built from a name in the command):
    /// each compiled once, the cache bounded. A pattern that does not
    /// compile is never kept: it throws each time.
    static func cachedCompile(_ pattern: String) throws(PatternCompileError) -> ICUCompiledPattern {
        if let kept = compiledPatterns.withLock({ $0[pattern] }) { return kept }
        let made = try ICUPatternEngine().compile(pattern)
        compiledPatterns.withLock { cache in
            if cache.count >= compiledPatternLimit { cache.removeAll(keepingCapacity: true) }
            cache[pattern] = made
        }
        return made
    }

    static let compiledPatternLimit = 512
    private static let compiledPatterns = Locked<[String: ICUCompiledPattern]>([:])

    public func matches(_ compiled: ICUCompiledPattern, in text: String) -> Bool {
        let full = NSRange(text.startIndex..., in: text)
        return compiled.regex.firstMatch(in: text, options: [], range: full) != nil
    }

    public func firstMatch(_ compiled: ICUCompiledPattern, in text: String) -> Range<String.Index>? {
        let full = NSRange(text.startIndex..., in: text)
        guard let match = compiled.regex.firstMatch(in: text, options: [], range: full) else {
            return nil
        }
        return Range(match.range, in: text)
    }

    /// ICU backtracking can go super-linear on adversarial input (a 6 KB
    /// `rm --recursive …` run took seconds). `.reportProgress` calls back
    /// per start position and per 10,000 engine steps, so the search counts
    /// its work and stops when `budget` says so, reporting `.exhausted`
    /// instead of running unbounded.
    public func search(
        _ compiled: ICUCompiledPattern,
        in text: String,
        budget: inout PatternBudget
    ) -> PatternSearch {
        guard budget.isSpent == false else { return .exhausted }
        let full = NSRange(text.startIndex..., in: text)
        var search = budget.beginSearch(textUnits: full.length)
        defer { budget.finish(search) }
        var found: NSRange?
        var exhausted = false
        // unsafe: Foundation hands the block a stop flag as a raw pointer; it
        // is only written inside the block, while the enumeration owns it.
        unsafe compiled.regex.enumerateMatches(in: text, options: [.reportProgress], range: full) { result, _, stop in
            if let result {
                found = result.range
                unsafe stop.pointee = true
            } else if search.progress() {
                exhausted = true
                unsafe stop.pointee = true
            }
        }
        if let found {
            // A hit whose range cannot map back is not a miss: fail closed.
            return Range(found, in: text).map(PatternSearch.match) ?? .exhausted
        }
        return exhausted ? .exhausted : .noMatch
    }
}
