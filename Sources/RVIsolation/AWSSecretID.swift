import Foundation

/// What `aws secretsmanager get-secret-value --secret-id` may be handed: a
/// secret name's own characters (letters, digits, `/ _ + = . @ -`) or an
/// `arn:aws…:secretsmanager:<region>:<account>:secret:<name>` ARN. Never a
/// URL: the AWS CLI loads `file://` and `fileb://` parameters from disk.
/// Checked when `--from` is parsed, when secrets.json is decoded, when a
/// Varlock schema is imported, and again just before the CLI runs.
package enum AWSSecretID {
    package static func isValid(_ text: String) -> Bool {
        guard text.isEmpty == false, text.utf8.count <= 2048, text.hasPrefix("-") == false,
            text.contains("://") == false
        else { return false }
        let nameByte: (UInt8) -> Bool = { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || "-_/+=.@".utf8.contains(byte)
        }
        if text.hasPrefix("arn:") {
            let parts = text.split(separator: ":", maxSplits: 6, omittingEmptySubsequences: false)
            return parts.count == 7 && parts[1].hasPrefix("aws") && parts[2] == "secretsmanager" && parts[5] == "secret"
                && parts[6].isEmpty == false && parts.allSatisfy { $0.utf8.allSatisfy(nameByte) }
        }
        return text.utf8.allSatisfy(nameByte)
    }
}
