/// A small QuickCheck: generate values from a seed, test a property, and
/// shrink the first failure to a smallest one that still fails (objc.io
/// "Functional Swift", chapter "Case Study: QuickCheck").
///
///     let found = Property.counterexample(
///         Gen.int(in: 0...1_000).array(count: 0...20), seed: 7, shrink: Shrink.array
///     ) { xs in xs.sorted() == xs.sorted().sorted() }
///     #expect(found == nil)
///
/// Pure Swift (no `import Testing`), so any test target can depend on it.

/// A value generator: a function of a seeded random source. Compose with
/// `map`, `flatMap`, `zip` and `array` instead of hand-written loops.
public struct Gen<Value> {
    public let run: (inout SplitMix64) -> Value

    public init(_ run: @escaping (inout SplitMix64) -> Value) {
        self.run = run
    }

    public func map<T>(_ transform: @escaping (Value) -> T) -> Gen<T> {
        Gen<T> { random in transform(self.run(&random)) }
    }

    public func flatMap<T>(_ next: @escaping (Value) -> Gen<T>) -> Gen<T> {
        Gen<T> { random in next(self.run(&random)).run(&random) }
    }

    /// An array whose length is drawn from `count`.
    public func array(count: ClosedRange<Int>) -> Gen<[Value]> {
        Gen<[Value]> { random in
            (0..<Int.random(in: count, using: &random)).map { _ in self.run(&random) }
        }
    }

    /// Pairs: this value, then `other`'s.
    public func zip<B>(_ other: Gen<B>) -> Gen<(Value, B)> {
        Gen<(Value, B)> { random in (self.run(&random), other.run(&random)) }
    }

    public func zip<B, C>(_ b: Gen<B>, _ c: Gen<C>) -> Gen<(Value, B, C)> {
        Gen<(Value, B, C)> { random in (self.run(&random), b.run(&random), c.run(&random)) }
    }

    /// The first `count` values from `seed`: fixed samples for a law test.
    public func samples(_ count: Int, seed: UInt64) -> [Value] {
        var random = SplitMix64(seed: seed)
        return (0..<count).map { _ in run(&random) }
    }
}

extension Gen {
    public static func always(_ value: Value) -> Gen {
        Gen { _ in value }
    }

    /// One of `values`, uniformly. `values` must not be empty.
    public static func element(of values: [Value]) -> Gen {
        precondition(values.isEmpty == false, "Gen.element(of:) needs at least one value")
        return Gen { random in values[random.below(values.count)] }
    }

    /// One of `generators`, uniformly. `generators` must not be empty.
    public static func oneOf(_ generators: [Gen]) -> Gen {
        precondition(generators.isEmpty == false, "Gen.oneOf needs at least one generator")
        return Gen { random in generators[random.below(generators.count)].run(&random) }
    }
}

extension Gen where Value: CaseIterable {
    public static var anyCase: Gen { element(of: Array(Value.allCases)) }
}

extension Gen where Value == Bool {
    public static var bool: Gen { Gen { random in random.next() & 1 == 1 } }
}

extension Gen where Value == Int {
    public static func int(in range: ClosedRange<Int>) -> Gen {
        Gen { random in Int.random(in: range, using: &random) }
    }
}

extension Gen where Value == String {
    /// A string of `length` characters drawn from `alphabet`.
    public static func string(from alphabet: [Character], length: ClosedRange<Int>) -> Gen {
        Gen<Character>.element(of: alphabet).array(count: length).map { String($0) }
    }
}

/// Candidate smaller values, most promising first. Shrinking stops when no
/// candidate still fails the property.
public enum Shrink {
    public static func none<T>(_: T) -> [T] { [] }

    /// Drop halves, then single elements, then shrink one element at a time.
    public static func array<T>(_ xs: [T]) -> [[T]] {
        array(xs, element: none)
    }

    public static func array<T>(_ xs: [T], element: (T) -> [T]) -> [[T]] {
        guard xs.isEmpty == false else { return [] }
        var out: [[T]] = [[]]
        if xs.count > 1 {
            out.append(Array(xs.prefix(xs.count / 2)))
            out.append(Array(xs.suffix(xs.count - xs.count / 2)))
        }
        for index in xs.indices {
            var shorter = xs
            shorter.remove(at: index)
            out.append(shorter)
        }
        for index in xs.indices {
            for smaller in element(xs[index]) {
                var copy = xs
                copy[index] = smaller
                out.append(copy)
            }
        }
        return out
    }

    /// Toward zero: 0, half, one step closer.
    public static func int(_ n: Int) -> [Int] {
        guard n != 0 else { return [] }
        var out = [0]
        if n / 2 != 0 { out.append(n / 2) }
        let step = n > 0 ? n - 1 : n + 1
        if step != 0, step != n / 2 { out.append(step) }
        return out
    }

    public static func string(_ s: String) -> [String] {
        array(Array(s)).map { String($0) }
    }
}

public enum Property {
    /// The first generated value that fails `holds`, shrunk; nil when all
    /// `iterations` pass. Same `seed`, same values, on every platform.
    public static func counterexample<Value>(
        _ gen: Gen<Value>,
        seed: UInt64,
        iterations: Int = 200,
        shrink: (Value) -> [Value] = Shrink.none,
        maxShrinkSteps: Int = 1_000,
        _ holds: (Value) -> Bool
    ) -> Counterexample<Value>? {
        var random = SplitMix64(seed: seed)
        for iteration in 0..<max(1, iterations) {
            let value = gen.run(&random)
            guard holds(value) == false else { continue }
            let (smallest, steps) = shrunk(value, shrink: shrink, maxSteps: maxShrinkSteps, holds)
            return Counterexample(value: smallest, original: value, seed: seed, iteration: iteration, shrinkSteps: steps)
        }
        return nil
    }

    /// Greedy shrink: take the first smaller candidate that still fails,
    /// repeat until none does or `maxSteps` runs out.
    static func shrunk<Value>(
        _ value: Value, shrink: (Value) -> [Value], maxSteps: Int, _ holds: (Value) -> Bool
    ) -> (Value, Int) {
        var current = value
        var steps = 0
        search: while steps < maxSteps {
            for candidate in shrink(current) where holds(candidate) == false {
                current = candidate
                steps += 1
                continue search
            }
            break
        }
        return (current, steps)
    }
}

public struct Counterexample<Value>: CustomStringConvertible {
    /// The smallest failing value shrinking found.
    public let value: Value
    /// The value as first generated.
    public let original: Value
    public let seed: UInt64
    public let iteration: Int
    public let shrinkSteps: Int

    public var description: String {
        "seed \(seed) iteration \(iteration): \(value) (shrunk \(shrinkSteps) steps from \(original))"
    }
}
