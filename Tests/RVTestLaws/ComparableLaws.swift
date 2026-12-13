/// Laws every hand-written `<` must keep. Swift's `sort`, `min`, `max` and
/// `Set`-then-sort dedupe assume `<` is a strict total order that agrees
/// with `==`: for any `a`, `b`, `c` in `samples`,
///
/// - irreflexive: `!(a < a)`
/// - trichotomy: exactly one of `a < b`, `b < a`, `a == b`
/// - transitive: `a < b && b < c` implies `a < c`
///
/// A `<` that ignores a field `==` compares breaks trichotomy: two unequal
/// values neither sort before the other, and their order then depends on
/// input order (or `Set` iteration order).
///
/// Use it in the test that owns a type's `<`:
///
///     #expect(strictTotalOrderViolations(samples) == [])
///
/// `Scripts/agent-rules.py comparable-law` requires one per hand-written
/// `<`. Samples should include near-equal values: pairs that differ in one
/// field each. O(n³) in `samples.count`; keep it under about 60. Pure Swift
/// (no `import Testing`), so any test target can depend on it.
public func strictTotalOrderViolations<T: Comparable>(_ samples: [T]) -> [String] {
    var found: [String] = []
    for a in samples where a < a {
        found.append("irreflexive: \(a) < itself")
    }
    for (i, a) in samples.enumerated() {
        for b in samples[(i + 1)...] {
            let holds = [a < b, b < a, a == b].filter { $0 }.count
            if holds != 1 {
                found.append("trichotomy: \(a) vs \(b): a<b \(a < b), b<a \(b < a), a==b \(a == b)")
            }
        }
    }
    for a in samples {
        for b in samples where a < b {
            for c in samples where b < c && !(a < c) {
                found.append("transitive: \(a) < \(b) < \(c) but not \(a) < \(c)")
            }
        }
    }
    return Array(found.prefix(20))
}
