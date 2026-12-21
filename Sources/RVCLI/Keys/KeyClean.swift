import Foundation
import RVFileStore
import RVIsolation

/// Takes kept keys' values out of the files they sit in, and puts them
/// back. The record says which line held which key, never a value: the
/// value is in the Keychain, and `rv undo` reads it from there.
enum KeyClean {
    struct Edit: Codable, Equatable, Sendable {
        /// The name rv keeps the value under.
        var kept: String
        /// The line without the value, on each side of it.
        var before: String
        var after: String
        /// The line rv wrote in its place.
        var now: String
    }

    struct File: Codable, Equatable, Sendable {
        var path: String
        var edits: [Edit]
    }

    struct Run: Codable, Equatable, Sendable {
        var time: Date
        var files: [File]
        var count: Int { files.reduce(0) { $0 + $1.edits.count } }
    }

    static let maximumBytes = 512 * 1024
    /// As long as rv keeps its other copies.
    static let kept: TimeInterval = 7 * 86_400

    static func url(_ configDirectory: URL) -> URL { configDirectory.appendingPathComponent("key-clean.json", isDirectory: false) }

    /// Newest last.
    static func runs(_ configDirectory: URL, now: Date = Date()) -> [Run] {
        guard case .success(let data?) = OwnerOnlyFile.read(url(configDirectory), maximumBytes: maximumBytes) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return ((try? decoder.decode([Run].self, from: data)) ?? []).filter { now.timeIntervalSince($0.time) < kept }
    }

    @discardableResult
    static func save(_ runs: [Run], _ configDirectory: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(runs) else { return false }
        return OwnerOnlyFile.write(data, to: url(configDirectory))
    }

    // MARK: The text

    /// `text` without each value: `NAME=` in a `.env` file, and in a shell
    /// file a comment, since an empty export would hide the real one.
    static func cleaned(_ text: String, shell: Bool, keys: [(name: String, kept: String, value: String)]) -> (text: String, edits: [Edit]) {
        var lines = text.components(separatedBy: "\n")
        var edits: [Edit] = []
        for index in lines.indices {
            let line = lines[index]
            for key in keys where assigns(line, key.name) {
                guard let range = line.range(of: key.value) else { continue }
                let before = String(line[..<range.lowerBound]), after = String(line[range.upperBound...])
                // Never a record that still holds the value.
                guard (before + after).contains(key.value) == false else { continue }
                let now = shell ? "# \(key.name) is in rv now (rv keys); rv undo puts it back" : before + after
                edits.append(Edit(kept: key.kept, before: before, after: after, now: now))
                lines[index] = now
                break
            }
        }
        return (lines.joined(separator: "\n"), edits)
    }

    private static func assigns(_ line: String, _ name: String) -> Bool {
        var rest = line.drop { $0 == " " || $0 == "\t" }
        if rest.hasPrefix("export") { rest = rest.dropFirst(6).drop { $0 == " " || $0 == "\t" } }
        guard rest.hasPrefix(name) else { return false }
        return rest.dropFirst(name.count).drop { $0 == " " || $0 == "\t" }.first == "="
    }

    /// `text` with each edit's value back on the first line rv wrote for
    /// it, and how many went back. A line changed since is left alone.
    static func restored(_ text: String, edits: [Edit], value: (String) -> String?) -> (text: String, back: Int) {
        var lines = text.components(separatedBy: "\n")
        var used = Set<Int>()
        var back = 0
        for edit in edits {
            guard let index = lines.indices.first(where: { used.contains($0) == false && lines[$0] == edit.now }),
                let value = value(edit.kept)
            else { continue }
            lines[index] = edit.before + value + edit.after
            used.insert(index)
            back += 1
        }
        return (lines.joined(separator: "\n"), back)
    }

    // MARK: The files

    /// Rewrites `path` in place, keeping its mode, only while it still
    /// holds `text`. Follows no link.
    static func write(_ new: String, over text: String, at path: String) -> Bool {
        let files = FileManager.default
        guard let attributes = try? files.attributesOfItem(atPath: path), attributes[.type] as? FileAttributeType == .typeRegular,
            (try? String(contentsOfFile: path, encoding: .utf8)) == text
        else { return false }
        let mode = attributes[.posixPermissions]
        guard (try? Data(new.utf8).write(to: URL(fileURLWithPath: path), options: [.atomic])) != nil else { return false }
        if let mode { try? files.setAttributes([.posixPermissions: mode], ofItemAtPath: path) }
        return true
    }

    /// Empties each file. The record is saved before a file is changed, so
    /// a run cut short can still be undone.
    static func clean(
        _ sightings: [KeyFind.Sighting], keptAs: (KeyFind.Sighting) -> String?, configDirectory: URL, now: Date = Date()
    ) -> (run: Run, failed: [String]) {
        var run = Run(time: now, files: [])
        var failed: [String] = []
        let earlier = runs(configDirectory, now: now)
        var order: [String] = []
        var byFile: [String: [KeyFind.Sighting]] = [:]
        for sighting in sightings {
            if case .app = sighting.place { continue }
            if byFile[sighting.file.path] == nil { order.append(sighting.file.path) }
            byFile[sighting.file.path, default: []].append(sighting)
        }
        for path in order {
            let mine = byFile[path] ?? []
            var shell = false
            if case .shell = mine.first?.place { shell = true }
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { failed.append(path); continue }
            let keys = mine.compactMap { sighting in
                keptAs(sighting).map { (name: sighting.name, kept: $0, value: String(decoding: sighting.value.bytes, as: UTF8.self)) }
            }
            let (new, edits) = cleaned(text, shell: shell, keys: keys)
            guard edits.isEmpty == false else { continue }
            run.files.append(File(path: path, edits: edits))
            guard save(earlier + [run], configDirectory), write(new, over: text, at: path) else {
                run.files.removeLast()
                save(earlier + (run.files.isEmpty ? [] : [run]), configDirectory)
                failed.append(path)
                continue
            }
        }
        return (run, failed)
    }

    /// Puts `run`'s values back. Lines changed since stay as they are.
    static func undo(_ run: Run, configDirectory: URL, value: (String) -> String?) -> (back: Int, files: Int, left: Int) {
        var back = 0, files = 0
        for file in run.files {
            guard let text = try? String(contentsOfFile: file.path, encoding: .utf8) else { continue }
            let (new, count) = restored(text, edits: file.edits, value: value)
            guard count > 0, write(new, over: text, at: file.path) else { continue }
            back += count
            files += 1
        }
        if back == run.count { save(runs(configDirectory).filter { $0 != run }, configDirectory) }
        return (back, files, run.count - back)
    }
}
