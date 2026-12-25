import Foundation
import RVDomain
import RVIsolation
import RVPresentation
import RVTheme

/// What a plain uninstall keeps, in rows with sizes (the mockup's
/// `Kept, in case you come back:` table). Rows that are empty are left out.
struct UninstallKept: Equatable, Sendable {
    struct Row: Equatable, Sendable {
        var label: String
        var detail: String
        /// nil: not measured (a walk that ran out of time) or not a size.
        var bytes: Int64?
    }

    var rows: [Row]
    /// What `Delete these too?` names: `keys, undo and boxes`.
    var names: String {
        let labels = rows.map(\.label)
        guard labels.count > 1 else { return labels.first ?? "" }
        return labels.dropLast().joined(separator: ", ") + " and " + (labels.last ?? "")
    }

    /// `12 keys · undo · boxes · rules and log`: what a reinstall finds.
    var summary: String {
        rows.map { row in
            row.label == "keys" ? (row.detail.split(separator: " ").first.map { "\($0) keys" } ?? "keys") : row.label
        }.joined(separator: " · ")
    }

    var totalBytes: Int64? {
        var total: Int64 = 0
        for row in rows where row.label != "keys" {
            guard let bytes = row.bytes else { return nil }
            total += bytes
        }
        return total
    }

    /// Box state under the config dir: the agent image, copies, sign-ins.
    static let boxParts: [(name: String, words: String)] = [
        ("microvm", "agent image"), ("boxes", "copies of your projects"), ("box-copy", "box copies"),
        ("box-trash", "box trash"), ("logins", "sign-ins"),
    ]

    /// Reads what is left after a plain uninstall. Every walk shares one
    /// time budget; a size it cannot finish is left out, never guessed.
    static func measure(
        configDirectory: String, otherDirectories: [String], storedSecrets: Int, keyStore: String,
        files: FileOps, budget: TimeInterval = 2
    ) -> UninstallKept {
        var clock = DirectorySizer(deadline: Date().addingTimeInterval(budget), files: files)
        var rows: [Row] = []
        if storedSecrets > 0 {
            rows.append(Row(label: "keys", detail: "\(storedSecrets) in \(keyStore)", bytes: nil))
        }
        let undo = configDirectory + "/undo"
        if files.fileExists(undo) {
            rows.append(Row(label: "undo", detail: "snapshots", bytes: clock.size(undo)))
        }
        var boxWords: [String] = []
        var boxBytes: Int64? = 0
        for part in boxParts where files.fileExists(configDirectory + "/" + part.name) {
            let size = clock.size(configDirectory + "/" + part.name)
            if size == 0 { continue }  // An empty folder keeps nothing.
            boxWords.append(part.words)
            boxBytes = boxBytes.flatMap { total in size.map { total + $0 } }
        }
        if boxWords.isEmpty == false {
            rows.append(Row(label: "boxes", detail: boxWords.joined(separator: ", "), bytes: boxBytes))
        }
        // Named on their own: they are most of the size, and "rules and log" is not them.
        let models = configDirectory + "/models"
        if files.fileExists(models) {
            rows.append(Row(label: "judge weights", detail: "the judge's model files", bytes: clock.size(models)))
        }
        let skip = Set(["undo", "models"] + boxParts.map(\.name))
        var restBytes: Int64? = 0
        var anyRest = false
        let entries = (try? files.fileManager.contentsOfDirectory(atPath: configDirectory)) ?? []
        for entry in entries where skip.contains(entry) == false {
            anyRest = true
            let size = clock.size(configDirectory + "/" + entry)
            restBytes = restBytes.flatMap { total in size.map { total + $0 } }
        }
        for directory in otherDirectories where files.fileExists(directory) {
            anyRest = true
            let size = clock.size(directory)
            restBytes = restBytes.flatMap { total in size.map { total + $0 } }
        }
        if anyRest {
            rows.append(Row(label: "rules and log", detail: "settings, decision log, audit log", bytes: restBytes))
        }
        return UninstallKept(rows: rows)
    }

    /// `38 MB`, `1.2 GB`, `512 KB`.
    static func size(_ bytes: Int64) -> String {
        let units = ["bytes", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var unit = 0
        while value >= 1000, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        if unit == 0 { return "\(bytes) bytes" }
        return value < 10 ? String(format: "%.1f %@", value, units[unit]) : "\(Int(value.rounded())) \(units[unit])"
    }

    func lines(ink: Ink) -> [String] {
        let labelWidth = (rows.map(\.label.count).max() ?? 0) + 3
        let detailWidth = (rows.map(\.detail.count).max() ?? 0) + 3
        return rows.map { row in
            let label = row.label.padding(toLength: labelWidth, withPad: " ", startingAt: 0)
            let size = row.bytes.map(Self.size) ?? ""
            let detail = size.isEmpty ? row.detail : row.detail.padding(toLength: detailWidth, withPad: " ", startingAt: 0) + size
            return "  " + label + ink.detail(detail)
        }
    }
}

/// Sums file sizes under a path, without following links, until a shared
/// deadline. nil once the deadline passes.
struct DirectorySizer {
    let deadline: Date
    let files: FileOps

    mutating func size(_ path: String) -> Int64? {
        guard Date() < deadline else { return nil }
        let manager = files.fileManager
        guard let attributes = try? manager.attributesOfItem(atPath: path) else { return 0 }
        if (attributes[.type] as? FileAttributeType) != .typeDirectory {
            return (attributes[.size] as? NSNumber)?.int64Value ?? 0
        }
        guard let walker = manager.enumerator(atPath: path) else { return 0 }
        var total: Int64 = 0
        var seen = 0
        while let entry = walker.nextObject() as? String {
            seen += 1
            if seen % 256 == 0, Date() >= deadline { return nil }
            guard let item = walker.fileAttributes, (item[.type] as? FileAttributeType) == .typeRegular else {
                _ = entry
                continue
            }
            total += (item[.size] as? NSNumber)?.int64Value ?? 0
        }
        return total
    }
}
