/// One key a project's `.env.schema` lists: its name and what the file says
/// about it, never a value.
public struct VarlockListedKey: Sendable, Equatable {
    public var name: String
    public var description: String?
    /// Marked `@optional` or `@required=false`.
    public var isOptional: Bool

    public init(name: String, description: String? = nil, isOptional: Bool = false) {
        self.name = name
        self.description = description
        self.isOptional = isOptional
    }
}
