import Foundation
import RVFileStore

/// What rv remembers of each kept key besides its value:
/// `~/.config/rv/key-facts.json` (0600). The date it was added, its last
/// four characters, so its owner can tell two keys apart, and what the
/// provider last said about it. Never the value.
package struct KeyFacts: Codable, Equatable, Sendable {
    package static let fileName = "key-facts.json"
    static let maximumBytes = 128 * 1024
    /// A shorter value has no ending on file: four of its characters would
    /// say too much of it.
    static let leastBytes = 20

    package enum Answer: String, Codable, Sendable {
        case works, limited, rejected
        /// Offline, no clear answer, or no way to ask.
        case notChecked
    }

    package struct Fact: Codable, Equatable, Sendable {
        package var added: Date
        package var ending: String?
        /// When the provider was last asked, and what it said.
        package var asked: Date?
        package var answer: Answer?

        package init(added: Date, ending: String? = nil, asked: Date? = nil, answer: Answer? = nil) {
            self.added = added
            self.ending = ending
            self.asked = asked
            self.answer = answer
        }

        /// The provider took the key when it was last asked.
        package var works: Bool { answer == .works || answer == .limited }
    }

    /// By Keychain item: names that read one item share its facts.
    package var items: [String: Fact] = [:]

    package init() {}

    /// The item `secret`'s facts are kept under.
    package static func item(_ secret: SecretDefinition) -> String {
        if case .keychain(let service, let account) = secret.source, service == SecretKeychain.service { return account }
        return secret.name
    }

    package subscript(_ secret: SecretDefinition) -> Fact? { items[Self.item(secret)] }

    /// `p7dc`, for a value long enough that four characters say little.
    package static func ending(_ value: Data) -> String? {
        guard value.count >= leastBytes, let text = String(data: value, encoding: .utf8) else { return nil }
        let last = String(text.suffix(4))
        return last.count == 4 && last.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F } ? last : nil
    }

    static func url(_ configDirectory: URL) -> URL { configDirectory.appendingPathComponent(fileName, isDirectory: false) }

    /// Empty when there is no file, or one rv cannot read: the screens then
    /// leave the facts out.
    package static func load(_ configDirectory: URL) -> KeyFacts {
        guard case .success(let data?) = OwnerOnlyFile.read(url(configDirectory), maximumBytes: maximumBytes) else {
            return KeyFacts()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { return try decoder.decode(KeyFacts.self, from: data) } catch { return KeyFacts() }
    }

    /// Best effort: a key works the same without its facts.
    @discardableResult
    package static func update(_ configDirectory: URL, _ change: (inout KeyFacts) -> Void) -> Bool {
        var facts = load(configDirectory)
        let before = facts
        change(&facts)
        guard facts != before else { return true }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do { return OwnerOnlyFile.write(try encoder.encode(facts), to: url(configDirectory)) } catch { return false }
    }

    /// `name` holds a new value from now on; what was said of the old one
    /// no longer counts.
    package static func stored(_ name: String, value: Data, _ configDirectory: URL, now: Date) {
        update(configDirectory) { $0.items[name] = Fact(added: now, ending: ending(value)) }
    }

    /// What the provider said of `name`'s value just now.
    package static func answered(_ name: String, _ answer: Answer, _ configDirectory: URL, now: Date) {
        update(configDirectory) { facts in
            facts.items[name]?.answer = answer
            facts.items[name]?.asked = now
        }
    }

    /// The key among `secrets` that holds `value` already. Only rv's own
    /// Keychain items are read, and only those whose ending could match.
    package func holder(of value: Data, among secrets: [SecretDefinition], resolver: SecretResolver) -> SecretDefinition? {
        let ending = Self.ending(value)
        return secrets.first { secret in
            guard case .keychain(SecretKeychain.service, _) = secret.source else { return false }
            if let kept = self[secret]?.ending, kept != ending { return false }
            guard case .success(let held) = resolver.resolve(secret.source) else { return false }
            return Data(held.bytes) == value
        }
    }
}
