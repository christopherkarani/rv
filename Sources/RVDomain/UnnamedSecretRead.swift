/// The words of a stop for a command that prints a secret file it does not
/// name. The reason carries the file, so a card can say how to leave it out.
package struct UnnamedSecretRead: Sendable, Equatable {
    /// As a person would write it: `packages/api/.env.local`.
    package var file: String

    private static let opening = "Prints the secrets in "
    private static let ending = ", a file it doesn't name."

    package init(file: String) {
        self.file = file
    }

    /// Nil: `reason` is another stop's.
    package init?(reason: String) {
        guard reason.hasPrefix(Self.opening), reason.hasSuffix(Self.ending) else { return nil }
        file = String(reason.dropFirst(Self.opening.count).dropLast(Self.ending.count))
    }

    package var reason: String { Self.opening + file + Self.ending }

    /// The file's own name.
    package var name: String { file.split(separator: "/").last.map(String.init) ?? file }
}
