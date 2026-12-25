import Foundation
import RVDomain
import RVIsolation
import RVPolicy

/// What rv shows a person about MCP configuration: one escaping for every
/// name, value and path a server's definition carries, so a hostile name
/// cannot redraw the terminal, and the review lines `rv mcp` prints.
/// Pure: every function takes what it renders and returns text.
public enum MCPReview {
    public static func reviewField(_ text: String) -> String {
        MCPDisplayedText.field(text)
    }

    public static func denyMissingIDMessage(_ id: String) -> String {
        "no MCP approval has id \(reviewField(id)) (see `rv mcp pending`)"
    }

    /// Quoted review values. `read_file` plus `shell` does not look like the
    /// single name `read_file, shell`.
    public static func quotedReviewFields(_ values: [String]) -> String {
        values.map { value in
            let quoted = reviewField(value)
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(quoted)\""
        }.joined(separator: ", ")
    }

    /// Double-quoted values safe to paste into a shell command: inside
    /// double quotes `$` and backticks still expand, so escape them (and
    /// the quote/backslash `quotedReviewFields` already handles).
    public static func shellQuotedReviewFields(_ values: [String]) -> String {
        values.map { value in
            let quoted = reviewField(value)
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "$", with: "\\$")
                .replacingOccurrences(of: "`", with: "\\`")
            return "\"\(quoted)\""
        }.joined(separator: ", ")
    }

    /// Quoted argument names. `path` plus `contents` does not look like the
    /// single name `path, contents`.
    public static func displayedArgumentKeys(_ keys: [String]) -> String {
        quotedReviewFields(keys)
    }

    public static func deniedLine(server: String, tool: String) -> String {
        "refused \(reviewField(server)) \(reviewField(tool))\n"
    }

    public static func capped(_ names: [String], limit: Int = 4) -> String {
        names.count <= limit
            ? names.joined(separator: ", ")
            : names.prefix(limit).joined(separator: ", ") + " +\(names.count - limit) more"
    }

    /// Terminal-safe spelling. CR, ESC, C1, line separators, and bidi marks stay
    /// visible as text so a password cannot be erased, concealed, or reordered.
    /// A literal backslash is doubled, so `\n` typed as text and a line break
    /// never look alike.
    public static func visible(_ text: String) -> String {
        visible(text, doublingBackslash: true)
    }

    /// `visible` for JSON text, which escapes its own backslashes and line
    /// breaks: doubling them again would only make it harder to read.
    public static func visibleJSON(_ json: String) -> String {
        visible(json, doublingBackslash: false)
    }

    private static func visible(_ text: String, doublingBackslash: Bool) -> String {
        var output = ""
        output.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                output += "\\n"
            } else if scalar == "\\", doublingBackslash {
                output += "\\\\"
            } else if concealsOnATerminal(scalar) {
                switch scalar.value {
                case 0x09: output += "\\t"
                case 0x0D: output += "\\r"
                case 0x1B: output += "\\u{001B}"
                default: output += "\\u{" + scalar.value.paddedDigits(width: 4, radix: 16, uppercase: true) + "}"
                }
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }

    /// A review that still contains a raw control or bidi mark would hide text on a terminal.
    /// True when the rendered review still carries a raw scalar the display
    /// layer escapes (controls, separators, format/bidi) — such a scalar
    /// could redraw or reorder what the person approved, or pass for a
    /// plain space or for nothing. This is the renderer's own predicate.
    public static func reviewConceals(_ review: String) -> Bool {
        review.unicodeScalars.contains { scalar in
            scalar != "\n" && DisplayedText.needsApprovalEscape(scalar)
        }
    }

    /// Anything invisible or text-reordering on a terminal, classified by
    /// property: controls, format characters (zero-width spaces, bidi
    /// controls, tag characters), line/paragraph separators, unassigned
    /// scalars, and default-ignorable code points (variation selectors,
    /// the combining grapheme joiner), and scalars that show as a plain space
    /// (U+00A0, U+2800, U+3000). Ordinary combining accents print.
    public static func concealsOnATerminal(_ scalar: Unicode.Scalar) -> Bool {
        if DisplayedText.needsApprovalEscape(scalar) { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .unassigned, .privateUse:
            return true
        default:
            return false
        }
    }

    public static func abbreviate(_ path: String, home: URL) -> String {
        let prefix = home.standardizedFileURL.path
        guard path.hasPrefix(prefix + "/") else { return path }
        return "~" + path.dropFirst(prefix.count)
    }

    /// The approval prompt's note for a tool that asks because of pinning.
    public static func pinWarning(_ binding: MCPToolBinding) -> String {
        switch binding.pinStatus {
        case .pinned: ""
        case .changed, .new:
            "(\(pinStatusText(binding.pinStatus)); definition sha256 \(binding.definitionHash.isEmpty ? "unknown" : binding.definitionHash)) "
        case .unverified: "(\(pinStatusText(binding.pinStatus))) "
        }
    }

    public static func pinStatusText(_ status: MCPToolPinStatus) -> String {
        switch status {
        case .pinned: "trusted"
        case .changed: "CHANGED since you trusted it"
        case .new: "not yet trusted"
        case .unverified: "not checked against your trusted tools"
        }
    }

    /// Why a signing operation failed, in the operator's terms. The key
    /// lives in the approvals custodian; when it cannot be reached,
    /// approvals stay disabled and the message says so.
    public static func signingFailureText(status: MCPApprovalKeyStatus) -> String {
        #if os(macOS)
        if status == .unavailable {
            return "rv's approvals custodian is unavailable — reinstall rv or run `rv setup`; MCP approvals stay disabled until it is reachable"
        }
        #elseif os(Linux)
        if status == .unavailable {
            return "rv's approvals custodian is not answering (systemctl status rv-mcp-custodian); MCP approvals "
                + "stay disabled until it is"
        }
        #endif
        return status == .enrolled
            ? "could not write \(MCPIntegrity.fileName)"
            : "could not create rv's approvals key (\(MCPApprovalKeyIdentity.keychainService))"
    }

    /// Sandbox network and writable paths, or `no sandbox` when the
    /// server declares none (serve refuses it where the cage is
    /// enforced; on a host without one it runs uncaged).
    public static func sandboxLines(_ server: MCPServerDefinition, indent: String = "") -> [String] {
        guard let sandbox = server.sandbox else { return ["\(indent)no sandbox"] }
        let writable = quotedReviewFields(
            MCPSandbox.disclosedWritePaths(server: server.name, policy: sandbox))
        return ["\(indent)sandbox network \(sandbox.network)", "\(indent)sandbox writable \(writable)"]
    }

    /// Every env binding, secret binding, and tool-list name, with no clip.
    public static func bindingLines(_ server: MCPServerDefinition, indent: String = "") -> [String] {
        var lines: [String] = []
        for (name, value) in server.environment.sorted(by: { $0.key < $1.key }) {
            lines.append("\(indent)env \(reviewField(name))=\(reviewField(value))")
        }
        for (name, secret) in server.secrets.sorted(by: { $0.key < $1.key }) {
            lines.append("\(indent)secret \(reviewField(name))=\(reviewField(secret))")
        }
        if server.tools.allow.isEmpty == false {
            lines.append("\(indent)allow " + quotedReviewFields(server.tools.allow))
        }
        if server.tools.ask.isEmpty == false {
            lines.append("\(indent)ask " + quotedReviewFields(server.tools.ask))
        }
        if server.tools.deny.isEmpty == false {
            lines.append("\(indent)deny " + quotedReviewFields(server.tools.deny))
        }
        for ruled in server.tools.rules {
            lines.append("\(indent)\(ruled.decision.rawValue) \(reviewField(ruled.rule.summary))")
        }
        if let remote = server.remote {
            lines.append(
                "\(indent)remote \(reviewField(MCPRedaction.url(remote.url.absoluteString).display)) (\(remote.transport.rawValue))")
            for (name, value) in remote.headers.sorted(by: { $0.key < $1.key }) {
                lines.append("\(indent)header \(reviewField(name)): \(reviewField(value))")
            }
        }
        return lines
    }

    /// One line per owner-set private network, so a trust review shows
    /// every range the file opens beyond public unicast.
    public static func allowedIPLines(_ sandbox: MCPSandboxPolicy) -> [String] {
        sandbox.allowedIPs.keys.sorted().flatMap { host in
            (sandbox.allowedIPs[host]?.entries ?? []).map { "    allowed_ips \(visible(host)) \($0)" }
        }
    }
}
