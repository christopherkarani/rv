import Foundation

extension SecretRunCommand {
    /// What `rv keys` shows for an `rv run` launch: the program's name and up
    /// to two plain subcommand words after it (`npm test`, `gh pr create`).
    /// A word stops the label unless it is short lowercase letters and
    /// dashes, so a URL, a path, a flag or a token never reaches the audit log.
    package static func label(_ command: [String]) -> String? {
        guard let program = command.first?.split(separator: "/").last.map(String.init), isPlainWord(program, limit: 64)
        else { return nil }
        let words = command.dropFirst().prefix(while: isSubcommandWord).prefix(2)
        return ([program] + words).joined(separator: " ")
    }

    /// Lowercase letters and dashes, at most 20: `test`, `pr`, `run-tests`. No digits, so no hex token.
    private static func isSubcommandWord(_ word: String) -> Bool {
        (1...20).contains(word.utf8.count) && word.utf8.first != 45
            && word.utf8.allSatisfy { (97...122).contains($0) || $0 == 45 }
    }

    private static func isPlainWord(_ word: String, limit: Int) -> Bool {
        guard (1...limit).contains(word.utf8.count), let first = word.utf8.first, (97...122).contains(first) else {
            return false
        }
        return word.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 || $0 == 95 }
    }
}
