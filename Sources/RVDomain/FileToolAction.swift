import Foundation

/// Closed file-tool kinds. Host aliases map onto these; Grep / Glob / MCP do not.
public enum FileToolKind: String, Sendable, Equatable, Codable {
    case read
    case edit
    case write

    /// Ledger / doctor name (`Read` / `Edit` / `Write`).
    public var ledgerName: String {
        switch self {
        case .read:
            "Read"
        case .edit:
            "Edit"
        case .write:
            "Write"
        }
    }

    /// `Read` / `read_file` → read; `Edit` / `edit_file` → edit; `Write` / `write_file` → write.
    public init?(toolName: String) {
        switch toolName {
        case "Read", "read_file":
            self = .read
        case "Edit", "edit_file":
            self = .edit
        case "Write", "write_file":
            self = .write
        default:
            return nil
        }
    }
}

/// Path extracted from a file-tool payload. Empty is representable (deny).
public struct FileToolPath: RawRepresentable, Hashable, Sendable, Equatable, Codable {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var isEmpty: Bool {
        rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// First non-empty of `file_path`, `path`, `target_file`, `target`.
    public static func firstPresent(_ values: String?...) -> FileToolPath? {
        firstPresent(Array(values))
    }

    fileprivate static func firstPresent(_ values: [String?]) -> FileToolPath? {
        for value in values {
            if let value, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                return FileToolPath(rawValue: value)
            }
        }
        return nil
    }
}

/// One Read / Edit / Write event. Packs never see this.
public struct FileToolAction: Sendable, Equatable, Codable {
    public var kind: FileToolKind
    public var path: FileToolPath
    /// For a search tool that answers with the lines it finds: the `rg` that
    /// prints the same. Nil for every other tool, and for a search that
    /// answers with names.
    public var search: ShellCommand?

    package init(kind: FileToolKind, path: FileToolPath, search: ShellCommand? = nil) {
        self.kind = kind
        self.path = path
        self.search = search
    }

    /// Host-adapter factory: closed kind plus first non-empty path key.
    /// Unknown tools are `nil` (foreign). Missing path keys yield an empty path.
    public static func make(
        toolName: String?,
        filePath: String? = nil,
        path: String? = nil,
        targetFile: String? = nil,
        target: String? = nil
    ) -> FileToolAction? {
        make(toolName: toolName, paths: [filePath, path, targetFile, target])
    }

    /// Variadic path-key trampoline in `file_path`, `path`, `target_file`, `target` order.
    public static func decoded(toolName: String?, paths: String?...) -> FileToolAction? {
        make(toolName: toolName, paths: Array(paths))
    }

    private static func make(toolName: String?, paths: [String?]) -> FileToolAction? {
        guard let kind = FileToolKind(toolName: toolName ?? "") else {
            return nil
        }
        let path = FileToolPath.firstPresent(paths) ?? FileToolPath(rawValue: "")
        return FileToolAction(kind: kind, path: path)
    }

    /// The files a patch changes, each once, in the order the patch names
    /// them. The patch is the text an agent hands its patch tool:
    /// `*** Add File: a`, `*** Update File: b`, `*** Delete File: c`,
    /// `*** Move to: d`, `*** Move File: e -> f`.
    ///
    /// Every line that starts with `***` and has a colon counts, whatever
    /// its verb, so a header an agent learns later is still looked at. A
    /// line that turns out to name no file only adds a name to look at.
    /// Empty when the patch names nothing.
    public static func patched(by patch: String) -> [FileToolAction] {
        var seen: Set<String> = []
        return patch.utf8.split(separator: UInt8(ascii: "\n"))
            .flatMap { files(inPatchLine: trimmed(Substring($0))) }
            .filter { $0.path.isEmpty == false && seen.insert($0.path.rawValue).inserted }
    }

    private static func files(inPatchLine line: String) -> [FileToolAction] {
        let bytes = line.utf8
        guard bytes.starts(with: "***".utf8), let colon = bytes.firstIndex(of: UInt8(ascii: ":")) else { return [] }
        let verb = line[..<colon].lowercased()
        let name = trimmed(line[bytes.index(after: colon)...])
        let kind: FileToolKind = verb.contains("update") ? .edit : .write
        let isPair = verb.contains("move") && verb.contains("file")
        let names = isPair ? name.split(separator: "->", maxSplits: 1).map(trimmed) : [name]
        return names.map { FileToolAction(kind: kind, path: FileToolPath(rawValue: $0)) }
    }

    /// Without what no reader takes as part of a name: white space, and the
    /// control and format characters (a byte order mark) some of them drop.
    private static func trimmed(_ text: Substring) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
    }
}
