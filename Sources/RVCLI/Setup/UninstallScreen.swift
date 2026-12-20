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
        ("microvm", "agent image"), ("box-copy", "box copies"), ("box-trash", "box trash"), ("logins", "sign-ins"),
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
            boxWords.append(part.words)
            let size = clock.size(configDirectory + "/" + part.name)
            boxBytes = boxBytes.flatMap { total in size.map { total + $0 } }
        }
        if boxWords.isEmpty == false {
            rows.append(Row(label: "boxes", detail: boxWords.joined(separator: ", "), bytes: boxBytes))
        }
        let skip = Set(["undo"] + boxParts.map(\.name))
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
            rows.append(Row(label: "the rest", detail: "settings, audit log, caches", bytes: restBytes))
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

/// `rv uninstall`'s screen (mockup sections uninstall and purge): each
/// removal a step with its time, what rv kept with sizes, one question, and
/// an honest last line. No shimmer: leaving is not celebrated.
struct UninstallScreen: UninstallPhases {
    var steps: InkSteps
    var ink: Ink { steps.ink }

    static let minimumNs: UInt64 = 600_000_000

    mutating func agentsStarting() {
        steps.begin("Taking rv off your agents")
    }

    mutating func agentsEnded(_ removed: Set<HookHost>?) {
        guard let removed else {
            steps.finish(minimum: Self.minimumNs) { _ in .stopped("Couldn't take rv off your agents") }
            return
        }
        let words = removed.isEmpty
            ? "No agent had rv's hook"
            : "Took rv off \(SetupScreenWords.commaNames(Array(removed)))"
        steps.finish(minimum: Self.minimumNs) { .done(words, detail: Ink.worthTiming($0)) }
    }

    mutating func serviceStarting() {
        steps.begin("Stopping rvd")
    }

    mutating func serviceEnded(judge: Bool?) {
        guard let judge else {
            steps.finish(minimum: Self.minimumNs) { _ in .stopped("Couldn't stop rvd") }
            return
        }
        let words = judge ? "Stopped rvd and the judge" : "Stopped rvd"
        steps.finish(minimum: Self.minimumNs) { .done(words, detail: Ink.worthTiming($0)) }
    }

    mutating func removingStarting() {
        steps.begin("Removing rv")
    }

    mutating func removed(bin: String, pathLines: [String], keptPathLines: [String], home: String) {
        let shown = SetupScreenWords.tilde(bin, home: home)
        steps.finish(minimum: Self.minimumNs) { .done("Removed rv from \(shown)", detail: Ink.worthTiming($0)) }
        for file in pathLines {
            steps.detail("and its PATH line in \(SetupScreenWords.tilde(file, home: home))")
        }
        for file in keptPathLines {
            steps.line("\(ink.watched) rv's PATH line is still in \(SetupScreenWords.tilde(file, home: home))")
            steps.detail("take out the line that ends with \(InstallerPathLine.marker)")
        }
    }

    /// A step that failed with the error still to come.
    mutating func failed() {
        guard steps.stepOpen else { return }
        steps.finish(minimum: 0) { _ in .stopped("rv couldn't finish removing itself") }
    }

    mutating func kept(_ kept: UninstallKept) {
        guard kept.rows.isEmpty == false else { return }
        steps.line()
        steps.line("Kept, in case you come back:")
        for line in kept.lines(ink: ink) { steps.line(line) }
    }

    mutating func goodbye(purged: Bool, seconds: Double, hadKept: Bool) {
        steps.line()
        if purged {
            steps.line("\(ink.done) rv is gone, with everything it kept.\(ink.timingIfWorthIt(seconds).map { " " + $0 } ?? "")")
            steps.detail("Your agents run unguarded now.")
        } else {
            steps.line("\(ink.done) rv is gone. Your agents run unguarded now.\(ink.timingIfWorthIt(seconds).map { " " + $0 } ?? "")")
        }
        steps.line()
        if purged == false || hadKept == false {
            steps.line(ink.hint(
                "Come back with everything as it was:", command: "curl -fsSL https://rykanv.com/install | sh"))
        }
        steps.line(ink.hint("One line on why you left helps:", command: "rykanv.com/bye"))
    }
}
