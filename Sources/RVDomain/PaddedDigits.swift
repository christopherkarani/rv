import Foundation

extension BinaryInteger {
    /// The integer as `printf("%0<width>d")` / `%0<width>x` / `%0<width>X`
    /// would write it: at least `width` characters, zeros after the sign.
    ///
    /// The memory-safe stand-in for `String(format:)` on integers. Darwin
    /// Foundation marks `String(format:)` `@unsafe` (C varargs read whatever
    /// the format names), and strict-memory-safety modules avoid it.
    public func paddedDigits(width: Int, radix: Int = 10, uppercase: Bool = false) -> String {
        let digits = String(magnitude, radix: radix, uppercase: uppercase)
        let sign = self < 0 ? "-" : ""
        let zeros = Swift.max(0, width - sign.count - digits.count)
        return sign + String(repeating: "0", count: zeros) + digits
    }
}

extension Double {
    /// `String(format:)` for one Double, such as `"%.2f"`; the format must
    /// name exactly one Double conversion. `String(format:)` is `@unsafe` in
    /// Darwin Foundation (C varargs) and plain in swift-corelibs-foundation,
    /// so only Darwin marks it.
    public func formatted(c format: StaticString) -> String {
        #if canImport(Darwin)
        // unsafe: the format is a literal that names exactly one Double, and one Double is passed.
        return unsafe String(format: "\(format)", self)
        #else
        return String(format: "\(format)", self)
        #endif
    }
}
