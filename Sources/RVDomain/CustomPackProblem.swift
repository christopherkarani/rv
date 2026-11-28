/// Why one custom pack did not load. `packID` is `custom.<stem>` when the
/// file name makes one.
public struct CustomPackProblem: Error, Equatable, Sendable {
    public var fileName: String
    public var packID: PackID?
    /// One line, plain words: `rule drop-tenant: pattern does not compile (...)`.
    public var why: String

    public init(fileName: String, packID: PackID?, why: String) {
        self.fileName = fileName
        self.packID = packID
        self.why = why
    }

    /// The pack id, or the file name (escaped) when it makes none.
    public var label: String {
        packID?.rawValue ?? DisplayedText.field(fileName)
    }
}
