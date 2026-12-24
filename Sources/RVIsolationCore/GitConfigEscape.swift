import Foundation

/// `value` as a git config file writes it: escaped, and quoted when git would
/// otherwise trim it or read a comment in it.
package func gitconfigEscape(_ value: String) -> String {
    let needsQuotes =
        value.hasPrefix(" ") || value.hasSuffix(" ")
            || value.hasPrefix("\t") || value.hasSuffix("\t")
            || value.contains(";") || value.contains("#")
    let escaped = value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
    return needsQuotes ? "\"\(escaped)\"" : escaped
}
