#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import Synchronization

/// Seams for `rv mcp`: where rv and the hosts keep configuration.
struct MCPEnvironment: Sendable {
    var configDirectory: URL
    var home: URL
    var processEnvironment: [String: String]
    var keychain: SecretKeychainWriter
    var managed: ManagedPolicyState = .none
    var approvalSigning: MCPApprovalSigning = .unavailable
    var presence = UserPresence { _, _ in .refused("no user presence available") }
    var oauthTokens: MCPOAuthTokenStore = .none
    /// Whether this process has a terminal the person can answer on. Trust
    /// and onboard ask for that first, so an agent's shell gets one line
    /// and the fix instead of a prompt nobody will answer. No terminal
    /// unless one is proven: `live` checks `/dev/tty`.
    var hasTerminal: @Sendable () -> Bool = { false }

    static func live(home: HomeDirectory) -> MCPEnvironment {
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        return MCPEnvironment(
            configDirectory: configDirectory,
            home: URL(fileURLWithPath: home.rawValue, isDirectory: true),
            processEnvironment: ProcessInfo.processInfo.environment,
            keychain: .live,
            managed: ManagedRun.installed(home: home),
            approvalSigning: .live(configDirectory: configDirectory, home: home.rawValue),
            presence: .live,
            oauthTokens: .live(configDirectory: configDirectory),
            hasTerminal: { MCPRun.controllingTerminalExists() }
        )
    }

    var approvals: MCPApprovalStore {
        MCPApprovalStore(configDirectory: configDirectory, signing: approvalSigning)
    }

    /// A fresh read of mcp.json. Launching and re-signing must not treat a
    /// passing result as permission to use a configuration read at another time.
    var integrity: MCPIntegrityStatus {
        MCPIntegrity.status(configDirectory: configDirectory, signing: approvalSigning)
    }
}

enum MCPRun {
    struct Row: Encodable, Equatable {
        var host: String
        var scope: String
        var configPath: String
        var name: String
        var status: String
        var command: String
        var environmentNames: [String]
        var headerNames: [String]
        var plaintextCredentials: [String]
        var governedServer: String?
        /// For `off` rows: why serve will not start it ("not governed: …").
        var offReason: String?
        /// For `off` rows: the command that fixes it.
        var next: String?
    }

    struct Problem: Encodable, Equatable {
        var path: String
        var message: String
    }

    struct Report: Encodable, Equatable {
        var servers: Int
        var direct: Int
        var blocked: Int
        /// `none`, `trusted`, or `untrusted` (mcp.json changed outside rv).
        var integrity: String
        var integrityProblem: String?
        var rows: [Row]
        var problems: [Problem]
        /// Servers whose `sandbox.hosts` serve in audit mode.
        var sandboxAudit: [String] = []
        /// Servers that ask for audit mode but enforce (organization policy
        /// or an untrusted mcp.json).
        var sandboxAuditIgnored: [String] = []

        var failing: [Row] {
            rows.filter { MCPEntryStatus(rawValue: $0.status)?.isAcceptable == false }
        }

        var passes: Bool { failing.isEmpty && problems.isEmpty && integrityProblem == nil }
    }

    /// mcp.json bytes and the configuration decoded from those exact bytes.
    /// Integrity is not checked here, so this does not prompt for the key.
    struct MCPStoredConfiguration: Sendable {
        var bytes: Data?
        var configuration: MCPConfiguration
    }

    /// One read of mcp.json, judged and decoded from those bytes. The
    /// signing verify may prompt after the read; it cannot change which
    /// bytes were judged.
    struct MCPBoundConfiguration: Sendable {
        var stored: MCPStoredConfiguration
        var integrity: MCPIntegrityStatus

        var configuration: MCPConfiguration { stored.configuration }
    }

    /// mcp.json with organization policy applied. An invalid managed policy fails closed.
    /// One read: the signature check runs on the same bytes that are decoded,
    /// so a file swapped between two reads cannot verify as another file.
    /// The `untrusted` flag describes the same bytes as `configuration`.
    static func configuration(_ environment: MCPEnvironment) -> Result<MCPConfiguration, CommandFailure> {
        boundConfiguration(environment).map(\.configuration)
    }

    static func readSnapshot(_ environment: MCPEnvironment) -> Result<MCPStoredConfiguration, CommandFailure> {
        if let reason = environment.managed.invalidReason {
            return .failure(CommandFailure("organization policy is invalid, so MCP is disabled: \(reason)"))
        }
        let bytes: Data?
        switch OwnerOnlyFile.read(
            MCPConfiguration.fileURL(configDirectory: environment.configDirectory),
            maximumBytes: MCPConfiguration.maximumBytes)
        {
        case .success(let data): bytes = data
        case .failure(let error): return .failure(CommandFailure(configurationError(error).message))
        }
        let decoded: MCPConfiguration
        if let bytes {
            switch MCPConfiguration.decode(bytes) {
            case .failure(let error): return .failure(CommandFailure(error.message))
            case .success(let configuration): decoded = configuration
            }
        } else {
            decoded = MCPConfiguration()
        }
        var configuration = decoded
        configuration.managed = environment.managed.policy
        return .success(MCPStoredConfiguration(bytes: bytes, configuration: configuration))
    }

    static func boundConfiguration(_ environment: MCPEnvironment) -> Result<MCPBoundConfiguration, CommandFailure> {
        let stored: MCPStoredConfiguration
        switch readSnapshot(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): stored = loaded
        }
        let integrity = MCPIntegrity.status(
            of: stored.bytes, configDirectory: environment.configDirectory, signing: environment.approvalSigning)
        var configuration = stored.configuration
        configuration.untrusted = integrity.isTrusted == false
        return .success(MCPBoundConfiguration(
            stored: MCPStoredConfiguration(bytes: stored.bytes, configuration: configuration), integrity: integrity))
    }

    /// File contents, ignoring the managed overlay and the untrusted flag.
    static func sameStoredConfiguration(_ lhs: MCPConfiguration, _ rhs: MCPConfiguration) -> Bool {
        var left = lhs
        var right = rhs
        left.managed = nil
        right.managed = nil
        left.untrusted = false
        right.untrusted = false
        return left == right
    }

    static func configurationError(_ error: OwnerOnlyFileError) -> MCPConfigurationError {
        switch error {
        case .unsafe(let reason): .unsafeFile(reason)
        case .unreadable: .unreadable
        case .oversized: .oversized
        }
    }

    /// True when mcp.json on disk is exactly `configuration.encoded()`.
    static func fileMatches(_ configuration: MCPConfiguration, configDirectory: URL) -> Bool {
        let expected = Data(configuration.encoded().prettyText.utf8)
        guard case .success(let actual?) = OwnerOnlyFile.read(
            MCPConfiguration.fileURL(configDirectory: configDirectory), maximumBytes: MCPConfiguration.maximumBytes)
        else { return false }
        return actual == expected
    }

    static func report(
        _ environment: MCPEnvironment, project: URL?, configuration: MCPConfiguration, rvExecutable: String
    ) -> Report {
        let inventory = MCPInventory.discover(
            home: environment.home, project: project, environment: environment.processEnvironment)
        let integrity = environment.integrity
        let secrets = try? SecretsConfiguration.load(configDirectory: environment.configDirectory).get()
        let rows = MCPInventoryRow.rows(inventory, configuration: configuration, rvExecutable: rvExecutable).map { row in
            let off = row.status == .governed
                ? offRefusal(row.entry, configuration: configuration, integrity: integrity, secrets: secrets)
                : nil
            return Row(
                host: row.entry.host.rawValue,
                scope: row.entry.scope.label,
                configPath: row.entry.configPath,
                name: row.entry.name,
                status: off == nil ? row.status.rawValue : MCPEntryStatus.off.rawValue,
                command: row.display,
                environmentNames: row.environmentNames,
                headerNames: row.headerNames,
                plaintextCredentials: row.plaintextCredentials,
                governedServer: row.entry.governedServer,
                offReason: off.map { "off · " + $0.reason },
                next: off?.next)
        }
        var problems = inventory.problems.map { Problem(path: $0.path, message: $0.message) }
        problems += sandboxProblems(configuration, configDirectory: environment.configDirectory)
        problems += argumentSecretProblems(configuration, configDirectory: environment.configDirectory)
        let auditing = configuration.servers.filter { $0.sandbox?.enforcement == .audit }
        return Report(
            servers: configuration.servers.count,
            direct: configuration.direct.count,
            blocked: configuration.blocked.count,
            integrity: integrity.label,
            integrityProblem: integrity.problem,
            rows: rows,
            problems: problems,
            sandboxAudit: auditing.filter {
                configuration.sandboxEnforcement(for: $0, integrity: integrity) == .audit
            }.map(\.name),
            sandboxAuditIgnored: auditing.filter {
                configuration.sandboxEnforcement(for: $0, integrity: integrity) == .enforce
            }.map(\.name))
    }

    /// The sandbox enforcement `rv mcp serve` applies: judged against the
    /// integrity of the same bytes it launches from.
    static func serveEnforcement(
        _ bound: MCPBoundConfiguration
    ) -> @Sendable (MCPServerDefinition) -> MCPSandboxEnforcement {
        let configuration = bound.configuration
        let integrity = bound.integrity
        return { configuration.sandboxEnforcement(for: $0, integrity: integrity) }
    }

    /// Audit mode is the owner's choice, so it warns instead of failing check.
    static func sandboxAuditLines(_ report: Report) -> [String] {
        let active = report.sandboxAudit.map {
            "warning: \(reviewField($0)) sandbox.hosts is in audit mode: other hosts are allowed and logged"
                + " (`rv audit tail --kind egress.observed`)"
        }
        let ignored = report.sandboxAuditIgnored.map {
            "note: \(reviewField($0)) asks for sandbox audit mode, but organization policy or an untrusted mcp.json"
                + " keeps it off; sandbox.hosts is enforced"
        }
        return active + ignored
    }

    static func listText(_ report: Report, home: URL) -> String {
        var lines = [
            "rv mcp.json: \(report.servers) gateway servers, \(report.direct) direct, \(report.blocked) blocked"
        ]
        if report.rows.isEmpty { lines.append("no MCP servers found in any host configuration") }
        var currentFile: String?
        let shownNames = report.rows.map { reviewField($0.name) }
        let width = min(28, shownNames.map(\.count).max() ?? 0)
        for row in report.rows {
            let file = "\(reviewField(row.host)) (\(row.scope == "user" ? "user" : "project"), \(reviewField(abbreviate(row.configPath, home: home))))"
            if file != currentFile {
                lines.append("")
                lines.append(file)
                currentFile = file
            }
            let name = reviewField(row.name)
            let padded = name.padding(toLength: max(width, name.count), withPad: " ", startingAt: 0)
            let status = reviewField(row.status).padding(toLength: 10, withPad: " ", startingAt: 0)
            lines.append("  \(padded)  \(status)  \(reviewField(row.command))")
            if let reason = row.offReason {
                lines.append("  " + String(repeating: " ", count: max(width, name.count)) + "  ✕ " + reviewField(reason))
            }
            var details: [String] = []
            if row.environmentNames.isEmpty == false { details.append("env " + capped(row.environmentNames.map(reviewField))) }
            if row.headerNames.isEmpty == false { details.append("headers " + row.headerNames.map(reviewField).joined(separator: ", ")) }
            if row.plaintextCredentials.isEmpty == false {
                details.append("plaintext credential: " + row.plaintextCredentials.map(reviewField).joined(separator: ", "))
            }
            if details.isEmpty == false {
                lines.append("  " + String(repeating: " ", count: max(width, row.name.count)) + "  " + details.joined(separator: " · "))
            }
        }
        lines.append("")
        lines.append(summary(report))
        lines += problemLines(report, home: home)
        if let problem = report.integrityProblem { lines.append("warning: " + reviewField(problem)) }
        lines += sandboxAuditLines(report)
        lines += nextLines(report)
        return lines.joined(separator: "\n") + "\n"
    }

    /// The fix for every `off` row, once each, last so it is ready to copy.
    static func nextLines(_ report: Report) -> [String] {
        var seen = Set<String>()
        return report.rows.compactMap(\.next).filter { seen.insert($0).inserted }.map { "→ " + reviewField($0) }
    }

    static func checkText(_ report: Report, home: URL) -> String {
        var lines: [String] = []
        if report.passes {
            lines.append("ok: every MCP server is governed by rv, allowed direct, or disabled (\(report.rows.count) checked)")
        } else {
            if let problem = report.integrityProblem {
                lines.append("untrusted  " + reviewField(problem))
                lines.append("  Fix: run `rv mcp trust`; it shows every server, host and range before you sign")
            }
            for row in report.failing {
                let status = MCPEntryStatus(rawValue: row.status)
                lines.append(
                    "\(reviewField(row.status))  \(reviewField(row.name))  \(reviewField(row.host)) \(reviewField(abbreviate(row.configPath, home: home)))")
                if let reason = row.offReason {
                    lines.append("  ✕ " + reviewField(reason))
                } else if let status {
                    lines.append("  \(status.explanation)")
                }
                if let status, let fix = fixLine(status: status, row: row) { lines.append(fix) }
            }
            lines += problemLines(report, home: home)
            lines.append(summary(report))
        }
        let leaks = report.rows.filter { $0.plaintextCredentials.isEmpty == false }
        if leaks.isEmpty == false {
            lines.append(
                "warning: \(leaks.count) host entr\(leaks.count == 1 ? "y holds" : "ies hold") plaintext credentials ("
                    + leaks.map { reviewField($0.name) }.joined(separator: ", ") + "); `rv mcp import` moves them into rv secrets")
        }
        lines += sandboxAuditLines(report)
        lines += nextLines(report)
        return lines.joined(separator: "\n") + "\n"
    }

    /// The exact next command for a failing row. Names and hosts go through
    /// the same review escaping as the rest of the output, so a hostile
    /// server name cannot redraw the terminal or forge the suggestion.
    static func fixLine(status: MCPEntryStatus, row: Row) -> String? {
        let host = reviewField(row.host)
        let name = shellQuotedReviewFields([row.name])
        switch status {
        case .bypass, .unreviewed:
            return "  Fix: `rv mcp add \(host) --server \(name)`"
        case .dangling:
            return "  Fix: `rv mcp setup --host \(host) --server \(name) --undo`, or define \(name) in mcp.json"
        case .blocked:
            return "  Fix: remove \(name) from \"blocked\" in mcp.json to review it"
        case .off:
            // Its fix is a `→` line at the end (`nextLines`).
            return nil
        case .governed, .direct, .disabled:
            return nil
        }
    }

    static func capped(_ names: [String], limit: Int = 4) -> String {
        names.count <= limit
            ? names.joined(separator: ", ")
            : names.prefix(limit).joined(separator: ", ") + " +\(names.count - limit) more"
    }

    /// Terminal-safe spelling. CR, ESC, C1, line separators, and bidi marks stay
    /// visible as text so a password cannot be erased, concealed, or reordered.
    static func visible(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                output += "\\n"
            } else if concealsOnATerminal(scalar) {
                switch scalar.value {
                case 0x09: output += "\\t"
                case 0x0D: output += "\\r"
                case 0x1B: output += "\\u{001B}"
                default: output += String(format: "\\u{%04X}", scalar.value)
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
    /// could redraw or reorder what the person approved. This is the
    /// renderer's own predicate: scalars it deliberately leaves raw
    /// (joiners, variation selectors) are shown, not concealing.
    static func reviewConceals(_ review: String) -> Bool {
        review.unicodeScalars.contains { scalar in
            scalar != "\n" && DisplayedText.needsEscape(scalar)
        }
    }

    /// Anything invisible or text-reordering on a terminal, classified by
    /// property: controls, format characters (zero-width spaces, bidi
    /// controls, tag characters), line/paragraph separators, unassigned
    /// scalars, and default-ignorable code points (variation selectors,
    /// the combining grapheme joiner). Ordinary combining accents print.
    static func concealsOnATerminal(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isDefaultIgnorableCodePoint { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .unassigned, .privateUse:
            return true
        default:
            return false
        }
    }

    static func summary(_ report: Report) -> String {
        let order: [MCPEntryStatus] = [.governed, .off, .direct, .bypass, .unreviewed, .blocked, .dangling, .disabled]
        let counts = order.compactMap { status -> String? in
            let count = report.rows.filter { $0.status == status.rawValue }.count
            return count == 0 ? nil : "\(count) \(status.rawValue)"
        }
        let files = Set(report.rows.map(\.configPath)).count
        let entries = report.rows.count == 1 ? "1 host entry" : "\(report.rows.count) host entries"
        return "\(entries) in \(files) file\(files == 1 ? "" : "s")" + (counts.isEmpty ? "" : ": " + counts.joined(separator: ", "))
    }

    /// Governed local servers `rv mcp serve` will refuse. Where the cage
    /// is enforced every local server needs an explicit sandbox, and a
    /// sandbox reaches the network only through `sandbox.hosts`.
    /// Elsewhere there is no cage yet: bare servers are named as uncaged,
    /// sandboxed ones (every one under the organization's
    /// `requireSandbox`) are refused. Blocked servers are refused either way.
    static func sandboxProblems(
        _ configuration: MCPConfiguration, configDirectory: URL, requireSandbox: Bool = MCPSandbox.enforced
    ) -> [Problem] {
        let path = MCPConfiguration.fileURL(configDirectory: configDirectory).path
        return configuration.servers.compactMap { server -> Problem? in
            guard server.remote == nil, configuration.isBlocked(server.name) == false else { return nil }
            if requireSandbox {
                if server.sandbox == nil {
                    return Problem(
                        path: path,
                        message: "\(server.name) has no sandbox; add \"sandbox\" to its mcp.json entry")
                }
                if server.sandbox?.network == true {
                    return Problem(
                        path: path,
                        message: "\(server.name) has sandbox network on; list the hosts it needs in sandbox.hosts")
                }
                return nil
            }
            let message = configuration.managed?.mcp.requireSandbox == true
                ? MCPPlatformSupport.organizationSandboxUnenforced(server: server.name)
                : server.sandbox == nil
                    ? MCPPlatformSupport.runsUncaged(server: server.name)
                    : MCPPlatformSupport.sandboxUnenforced(server: server.name)
            return Problem(path: path, message: message)
        }
    }

    /// Local servers that name a secret in their args: serve never starts
    /// them, because a process's arguments are readable by every user.
    static func argumentSecretProblems(_ configuration: MCPConfiguration, configDirectory: URL) -> [Problem] {
        let path = MCPConfiguration.fileURL(configDirectory: configDirectory).path
        return configuration.servers.compactMap { server in
            MCPLaunchPlanner.argumentSecret(server).map {
                Problem(path: path, message: "\(server.name): " + MCPLaunchPlanner.argumentSecretMessage($0))
            }
        }
    }

    static func problemLines(_ report: Report, home: URL) -> [String] {
        report.problems.map {
            "problem: \(reviewField(abbreviate($0.path, home: home))): \(reviewField($0.message))"
        }
    }

    static func abbreviate(_ path: String, home: URL) -> String {
        let prefix = home.standardizedFileURL.path
        guard path.hasPrefix(prefix + "/") else { return path }
        return "~" + path.dropFirst(prefix.count)
    }
}
