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
