import Foundation
import RVDomain
import RVIsolation
import RVSecrets

/// The keys sitting in a project's own `.env` files, where any agent on the
/// Mac could read them. Values stay in memory (`FoundKeyValue` prints as
/// nothing) and only `rv keys find` keeps one.
enum ProjectEnvFiles {
    static let names = [
        ".env", ".env.local", ".env.development", ".env.development.local", ".env.test", ".env.production",
        ".env.production.local", ".dev.vars",
    ]
    static let maximumBytes = 256 * 1024

    struct Found: Sendable, Equatable {
        var name: String
        var value: FoundKeyValue
        var file: URL
    }

    /// Each secret-looking `NAME=value` in `root`'s own files. Follows no
    /// link and reads nothing larger than 256 KB.
    static func keys(in root: URL) -> [Found] {
        names.flatMap { keys(in: root.appendingPathComponent($0, isDirectory: false), kind: .dotenv) }
    }

    static func keys(in file: URL, kind: ProjectSecretMask.FileKind) -> [Found] {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let size = attributes[.size] as? Int, size <= maximumBytes,
            let text = try? String(contentsOf: file, encoding: .utf8)
        else { return [] }
        var found: [Found] = []
        _ = ProjectSecretMask.mask(text, kind: kind) { name, value, _ in
            if SecretsConfiguration.isVariableName(name), KeyScan.isRealValue(value) {
                found.append(Found(name: name, value: FoundKeyValue(bytes: Data(value.utf8)), file: file))
            }
            return nil
        }
        return found
    }
}
