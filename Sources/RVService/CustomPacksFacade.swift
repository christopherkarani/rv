#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVPacks
import RVPolicy

/// The CLI's door to the owner's custom packs (G5): refusals by name,
/// trying a pack file before it is installed, and `rv packs new`.
public enum CustomPacksFacade {
    /// The category (and id prefix) every custom pack carries.
    public static let category = CustomPack.namespace

    /// Why the custom pack `name` (`custom.acme` or `acme`) did not load, or
    /// nil when it loaded or is no custom pack.
    public static func refusal(for name: String, home: HomeDirectory?) -> CustomPackProblem? {
        guard let library = try? PackLibraries.current(home: home) else { return nil }
        let id = PackID(validating: name).flatMap { CustomPack.stem(of: $0) != nil ? $0 : nil }
            ?? CustomPack.packID(stem: name)
        return id.flatMap(library.custom.problem(for:))
    }

    /// A pack argument that names a file (`./acme.json`, `~/x/acme.json`)
    /// rather than a pack id.
    public static func isPath(_ argument: String) -> Bool {
        argument.contains("/") || argument.hasSuffix(".json")
    }

    /// One pack file's examples, run as `rv packs test` runs them.
    public struct FileTrial: Equatable, Sendable {
        public var packID: PackID
        public var runs: [RuleExampleRun]
        /// The same pack is already in the packs folder and loaded.
        public var installed: Bool
    }

    /// Validates the file exactly as the packs folder is validated (its id
    /// names the file it would be: `custom.acme` is `acme.json`), then runs
    /// its examples beside the day-one packs. Writes nothing. Throws when
    /// the bundled packs cannot be read.
    public static func tryFile(path: String, home: HomeDirectory?) throws -> Result<FileTrial, CustomPackProblem> {
        let library = try PackLibraries.current(home: home)
        let documents = try PackRegistry.loadAllDocuments()
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let shown = url.lastPathComponent
        guard let data = readFile(url) else {
            return .failure(CustomPackProblem(
                fileName: shown, packID: nil,
                why: "rv cannot read it (a regular file of at most \(CustomPackLimits.maxFileBytes / 1024) KB)"))
        }
        let stem = writtenStem(data) ?? String(shown.dropLast(shown.hasSuffix(".json") ? 5 : 0))
        let result = CustomPack.load(
            fileName: stem + ".json", data: data, builtIn: library.builtInIndex,
            patternProblem: CustomPackDirectory.patternProblem)
        switch result {
        case .failure(let problem):
            return .failure(problem)
        case .success(let document):
            let probe = PackProbe(documents: documents + [document])
            return .success(FileTrial(
                packID: document.id, runs: probe.runExamples(of: document.id) ?? [],
                installed: library.customDocuments.contains(document)))
        }
    }

    /// `rv packs new <name>`'s refusal.
    public enum NewPackError: Error, Equatable, Sendable {
        case invalidName
        case exists(path: String)
        case unwritable(path: String)
    }

    /// Writes a starter pack to `~/.config/rv/packs/<name>.json` that loads
    /// and passes `rv packs test` as written. Never overwrites. Returns the
    /// pack id and the file's path.
    public static func scaffold(name: String, home: HomeDirectory) throws -> (id: PackID, path: String) {
        guard let id = CustomPack.packID(stem: name) else { throw NewPackError.invalidName }
        let folder = CustomPackDirectory.url(home: home)
        let file = CustomPackDirectory.fileURL(home: home, stem: name)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw NewPackError.unwritable(path: folder.path)
        }
        // unsafe: open gets String arguments as C strings that live for the call; buffer pointers are used
        // only inside their closure, with the buffer's own count.
        let fd = unsafe open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw errno == EEXIST ? NewPackError.exists(path: file.path) : NewPackError.unwritable(path: file.path)
        }
        defer { close(fd) }
        let bytes = Array(starter(stem: name, id: id).utf8)
        let written = bytes.withUnsafeBytes { unsafe write(fd, $0.baseAddress, $0.count) }
        guard written == bytes.count else { throw NewPackError.unwritable(path: file.path) }
        return (id, file.path)
    }

    /// A starter pack for a tool named like the pack: one rule, its safer
    /// command and examples, all passing.
    static func starter(stem: String, id: PackID) -> String {
        let tool = stem.replacingOccurrences(of: "_", with: "-")
        return """
        {
          "schema_version": 1,
          "id": "\(id.rawValue)",
          "name": "\(stem)",
          "description": "Stops \(tool) commands that destroy things.",
          "keywords": ["\(tool)"],
          "destructive_patterns": [
            {
              "name": "destroy",
              "pattern": "\\\\b\(tool)\\\\s+(?:destroy|drop|wipe)\\\\b",
              "severity": "high",
              "description": "\(tool) destroy removes it for good.",
              "safer_command": "\(tool) status",
              "examples": {
                "stop": ["\(tool) destroy prod"],
                "allow": ["\(tool) status", "\(tool) list"]
              }
            }
          ]
        }

        """
    }

    /// The stem the file's own id names (`custom.acme` → `acme`).
    /// The stem the file's own `id` names, when every parser agrees on it.
    /// A repeated or ambiguous key falls back to the file name, so the
    /// refusal names the same pack on every platform (JSONSerialization
    /// keeps a repeated key's last value on Linux, its first on macOS).
    private static func writtenStem(_ data: Data) -> String? {
        guard CustomPack.readsUnambiguously(data),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = (object["id"] as? String).flatMap(PackID.init(validating:)),
              let stem = CustomPack.stem(of: id), CustomPack.isValidStem(stem)
        else { return nil }
        return stem
    }

    private static func readFile(_ url: URL) -> Data? {
        CustomPackDirectory.readBounded(url.path, followLinks: true)
    }
}
