import Foundation
import RVFileStore

/// The keys one project lists in its `.env.schema`: the file Varlock reads
/// too, with names and no values. A cloned project can name any key it
/// likes; it can only narrow what an agent there gets, and never says where
/// a key is sent.
package struct ProjectKeys: Equatable, Sendable {
    package static let fileName = ".env.schema"

    package var root: URL
    package var keys: [VarlockListedKey]

    package init(root: URL, keys: [VarlockListedKey]) {
        self.root = root
        self.keys = keys
    }

    /// `shop`.
    package var name: String { root.lastPathComponent }

    package enum Reading: Equatable, Sendable {
        case none
        case found(ProjectKeys)
        /// There is a file, and why rv cannot read it.
        case unreadable(URL, String)
    }

    /// The nearest `.env.schema` from `directory` up to the project's top
    /// (its `.git`), never at or above `home`.
    package static func find(from directory: URL, home: URL) -> Reading {
        switch folder(from: directory, home: home) {
        case .listed(let root): read(root.appendingPathComponent(fileName, isDirectory: false))
        case .unlisted, nil: .none
        }
    }

    /// The top of the project `directory` is in, when it lists no keys.
    package static func unlistedRoot(from directory: URL, home: URL) -> URL? {
        if case .unlisted(let root) = folder(from: directory, home: home) { return root }
        return nil
    }

    private enum Folder { case listed(URL), unlisted(URL) }

    private static func folder(from directory: URL, home: URL) -> Folder? {
        let files = FileManager.default
        var folder = directory.standardizedFileURL
        let stop = home.standardizedFileURL.path
        while folder.path != stop, folder.path != "/" {
            if files.fileExists(atPath: folder.appendingPathComponent(fileName, isDirectory: false).path) { return .listed(folder) }
            if files.fileExists(atPath: folder.appendingPathComponent(".git").path) { return .unlisted(folder) }
            folder = folder.deletingLastPathComponent()
        }
        return nil
    }

    package static func read(_ schema: URL) -> Reading {
        guard let handle = try? FileHandle(forReadingFrom: schema),
            let data = try? handle.read(upToCount: VarlockSchema.maximumBytes + 1),
            let text = String(data: data, encoding: .utf8)
        else { return .unreadable(schema, "it isn't text rv can read") }
        switch VarlockSchema.listed(text) {
        case .failure(let error): return .unreadable(schema, error.message)
        case .success(let keys): return .found(ProjectKeys(root: schema.deletingLastPathComponent(), keys: keys))
        }
    }

    /// The keys it lists that rv does not keep; optional ones are never
    /// missing.
    package func missing(_ kept: Set<String>) -> [VarlockListedKey] {
        keys.filter { $0.isOptional == false && kept.contains($0.name) == false }
    }
}

/// A service's test and live keys under one name. The one agents use keeps
/// the plain name; the live one is `STRIPE_SECRET_KEY__live`.
package enum KeyPair {
    package static let liveSuffix = "__live"

    package static func live(_ name: String) -> String { name + liveSuffix }
    package static func isLive(_ name: String) -> Bool { name.hasSuffix(liveSuffix) && name.count > liveSuffix.count }
    package static func base(_ name: String) -> String { isLive(name) ? String(name.dropLast(liveSuffix.count)) : name }

    /// Whether a value is a live key, for the services that say so in the
    /// key itself. Nil when the value does not tell.
    package static func saysLive(_ value: String) -> Bool? {
        if value.hasPrefix("sk_live_") || value.hasPrefix("rk_live_") { return true }
        if value.hasPrefix("sk_test_") || value.hasPrefix("rk_test_") { return false }
        return nil
    }
}

extension SecretsConfiguration {
    /// The same keys, with the live value behind each name in `names`. The
    /// plain name's own rules still say where it goes and what it may do.
    package func usingLive(_ names: some Collection<String>) -> SecretsConfiguration {
        guard names.isEmpty == false else { return self }
        var changed = self
        for index in changed.secrets.indices where names.contains(changed.secrets[index].name) {
            guard let live = secret(named: KeyPair.live(changed.secrets[index].name)) else { continue }
            changed.secrets[index].source = live.source
        }
        return changed
    }
}

/// What rv remembers about projects and keys:
/// `~/.config/rv/key-projects.json` (0600). Names, folders and dates, never
/// a value.
package struct KeyProjects: Codable, Equatable, Sendable {
    package static let file = "key-projects.json"
    static let maximumBytes = 512 * 1024
    /// A project not opened for this long leaves the list.
    static let kept: TimeInterval = 90 * 86_400

    /// A key an agent said it needs, and what for.
    package struct Ask: Codable, Equatable, Sendable {
        package var name: String
        package var agent: String?
        package var why: String?
        package var time: Date

        package init(name: String, agent: String?, why: String?, time: Date) {
            self.name = name
            self.agent = agent
            self.why = why
            self.time = time
        }
    }

    package struct Project: Codable, Equatable, Sendable {
        package var seen: Date
        /// Keys whose live value the owner allowed here.
        package var live: [String] = []
        package var asks: [Ask] = []
        /// The offer to write `.env.schema` was turned down.
        package var noList = false

        package init(seen: Date) { self.seen = seen }
    }

    package var projects: [String: Project] = [:]

    package init() {}

    static func url(_ configDirectory: URL) -> URL { configDirectory.appendingPathComponent(file, isDirectory: false) }

    /// Nil when the file is there and cannot be read.
    package static func load(_ configDirectory: URL) -> KeyProjects? {
        switch OwnerOnlyFile.read(url(configDirectory), maximumBytes: maximumBytes) {
        case .failure: return nil
        case .success(nil): return KeyProjects()
        case .success(let data?):
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode(KeyProjects.self, from: data)
        }
    }

    /// The names whose live value the owner allowed in `root`. None when
    /// the file cannot be read: the test key stays.
    package static func live(in root: String, _ configDirectory: URL) -> [String] {
        load(configDirectory)?.projects[root]?.live ?? []
    }

    /// Reads, changes and writes the file. False when it could not. A
    /// live key added to a project loosens: that goes through `setLive`,
    /// on the owner's word and in the audit log, never through here.
    @discardableResult
    package static func update(_ configDirectory: URL, _ change: (inout KeyProjects) -> Void) -> Bool {
        guard var projects = load(configDirectory) else { return false }
        let before = projects
        change(&projects)
        guard projects != before else { return true }
        return save(projects, configDirectory)
    }

    static func save(_ projects: KeyProjects, _ configDirectory: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(projects) else { return false }
        return OwnerOnlyFile.write(data, to: url(configDirectory))
    }

    /// Notes that `root` was opened, at most once an hour, and lets go of
    /// projects long gone.
    package static func see(_ root: URL, _ configDirectory: URL, now: Date = Date()) {
        update(configDirectory) { projects in
            if let seen = projects.projects[root.path]?.seen, now.timeIntervalSince(seen) < 3_600 { return }
            projects.projects[root.path, default: Project(seen: now)].seen = now
            projects.projects = projects.projects.filter { now.timeIntervalSince($0.value.seen) < kept }
        }
    }
}
