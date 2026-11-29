/// Why one custom pack did not load. `packID` is `custom.<stem>` when the
/// file name makes one.
public struct CustomPackProblem: Error, Equatable, Sendable {
    public var fileName: String
    public var packID: PackID?
    /// One line, plain words: `rule drop-tenant: pattern does not compile (...)`.
    public var why: String
    /// The pack's own keywords when rv could still read them (the file is
    /// JSON with a `keywords` list). An enabled pack that did not load still
    /// stops commands with one of these words, so a refusal fails closed.
    public var keywords: [String]

    public init(fileName: String, packID: PackID?, why: String, keywords: [String] = []) {
        self.fileName = fileName
        self.packID = packID
        self.why = why
        self.keywords = keywords
    }

    /// The pack id, or the file name (escaped) when it makes none.
    public var label: String {
        packID?.rawValue ?? DisplayedText.field(fileName)
    }
}
