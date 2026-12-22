extension String {
    /// The text of a NUL-terminated C buffer that a call such as `readlink`,
    /// `inet_ntop` or `_NSGetExecutablePath` filled: the bytes before the
    /// first NUL (all of them when there is none), with invalid UTF-8
    /// repaired as `String(cString:)` repairs it. Replaces that initializer's
    /// deprecated array overload.
    public init(nulTerminated buffer: some Collection<CChar>) {
        self.init(decoding: buffer.lazy.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
