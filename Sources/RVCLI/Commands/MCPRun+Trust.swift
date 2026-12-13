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

/// `rv mcp trust`: sign mcp.json and the queued tool definitions after the owner reviews them.
extension MCPRun {
    /// Signs mcp.json as it is now, after showing what it allows and confirming presence.
    static func trust(
        environment: MCPEnvironment, show: @Sendable (String) -> Void
    ) async -> Result<String, CommandFailure> {
        if environment.approvalSigning.custodyIsSameUser { return .failure(CommandFailure(MCPPlatformSupport.trustUnavailable)) }
        guard environment.hasTerminal() else { return .failure(needsTerminal("trust", "nothing was signed")) }
        let url = MCPConfiguration.fileURL(configDirectory: environment.configDirectory)
        let data: Data
        switch OwnerOnlyFile.read(url, maximumBytes: MCPConfiguration.maximumBytes) {
        case .success(nil): return .failure("there is no mcp.json to trust")
        case .success(let bytes?): data = bytes
        case .failure: return .failure("mcp.json is unreadable or unsafe")
        }
        let configuration: MCPConfiguration
        switch MCPConfiguration.decode(data) {
        case .failure(.invalid("repeats a JSON key")):
            return .failure("mcp.json repeats a JSON key; nothing signed")
        case .failure(let error): return .failure(CommandFailure(error.message))
        case .success(let decoded): configuration = decoded
        }
        let configTrusted = MCPIntegrity.status(
            of: data, configDirectory: environment.configDirectory, signing: environment.approvalSigning) == .trusted
        let pinStore = MCPToolPinStore(configDirectory: environment.configDirectory, signing: environment.approvalSigning)
        // Where `rv mcp serve` cannot rely on pins (see `MCPToolPinStore.pinning`), there is nothing to pin.
        var tools = ToolTrustReview()
        // Pins that cannot be read are left alone; mcp.json can still be
        // signed, and the owner is told pinning was skipped.
        var pinningSkipped: String?
        if environment.approvalSigning.honorsGrants {
            switch toolTrustReview(pinStore, servers: configuration.servers.map(\.name)) {
            case .failure(let failure) where configTrusted: return .failure(CommandFailure("\(failure.reason); nothing trusted"))
            case .failure(let failure): pinningSkipped = "MCP tool pinning skipped: \(failure.reason)"
            case .success(let review): tools = review
            }
        }
        // Nothing of a configured server to pin: still drop queued tools of
        // servers no longer in mcp.json, so they stop taking queue space.
        // Only by a server list the owner stands behind: the signed mcp.json
        // here, or this one once the owner has confirmed and it is signed.
        let pruneUnconfigured = tools.isEmpty && environment.approvalSigning.honorsGrants && pinningSkipped == nil
        if configTrusted, tools.isEmpty {
            if pruneUnconfigured { pinStore.pruneReview(configured: Set(configuration.servers.map(\.name))) }
            return .success("mcp.json already matches rv's signature; nothing to trust\n" + tools.waitingHint)
        }
        let digest = RVDigest.sha256Hex([UInt8](data))
        var review = ""
        var prompt = ""
        if configTrusted == false {
            let secrets = SecretsConfiguration.load(configDirectory: environment.configDirectory)
            if let refusal = MCPReview.placeholderSigningRefusal(configuration, secrets: secrets) {
                return .failure(CommandFailure(refusal))
            }
            review = MCPReview.trustReview(configuration, secrets: secrets) + "\nsha256 \(digest)"
            guard review.contains("sha256 \(digest)"), MCPReview.trustReviewShowsEveryLiteral(configuration, review) else {
                return .failure("trust review omitted a literal value; nothing signed")
            }
            prompt = "rv: trust mcp.json sha256 \(digest)\n\(review)"
        }
        if tools.isEmpty == false {
            review += (review.isEmpty ? "" : "\n") + tools.text
            prompt += (prompt.isEmpty ? "" : "\n") + "rv: trust MCP tool definitions sha256 \(tools.digest)\n\(tools.summary)"
        }
        if let pinningSkipped { review += "\n" + pinningSkipped }
        show(review + "\n")
        // The reason-bearing confirmation is the authentication: the
        // custodian's key prompt carries no context about what is trusted.
        let outcome = await environment.presence.confirm(prompt, .deviceOwner)
        guard case .confirmed(let method) = outcome else {
            let refusal = if case .refused(let why) = outcome { why } else { "not confirmed" }
            return .failure(CommandFailure("not trusted: \(refusal)"))
        }
        // The integrity check above may already have authenticated the
        // custodian's key context; end that window so signing prompts for
        // itself, after this review rather than before it.
        environment.approvalSigning.beginFreshAuth()
        var done: [String] = []
        if configTrusted == false {
            let sign = { MCPIntegrity.sign(data, configDirectory: environment.configDirectory, signing: environment.approvalSigning) }
            let signed: Bool
            if let event = sandboxAuditChange(configuration, sha256: digest, method: method) {
                // Audit mode loosens sandbox.hosts: record it before signing, or refuse.
                do {
                    signed = try ConfigChangeAudit.commit(event, configDirectory: environment.configDirectory) {
                        guard sign() else { throw MCPTrustSigningFailed() }
                        return true
                    }
                } catch let unrecorded as ConfigChangeUnrecorded {
                    return .failure(CommandFailure("\(unrecorded)", exitCode: ConfigChangeRefusal.exitCode))
                } catch {
                    signed = false
                }
            } else {
                signed = sign()
            }
            guard signed else {
                return .failure(CommandFailure(MCPReview.signingFailureText(status: environment.approvalSigning.status())))
            }
            guard environment.integrity == .trusted else {
                return .failure("mcp.json changed while you reviewed it; run `rv mcp trust` again")
            }
            auditOrLog(
                AuditEvent(
                    time: Date(), kind: .mcpApproval, decision: .allowed, subject: MCPConfiguration.fileName,
                    reason: "mcp.json trusted", source: "rv mcp trust",
                    detail: ["method": method, "sha256": RVDigest.sha256Hex([UInt8](data))]),
                configDirectory: environment.configDirectory)
            done.append("trusted mcp.json; rv signs it again on every change it makes")
        }
        if pruneUnconfigured { pinStore.pruneReview(configured: Set(configuration.servers.map(\.name))) }
        if tools.isEmpty == false {
            switch pinStore.trust(
                reviewed: tools.reviewed, expectedPins: tools.expectedPins, configured: Set(configuration.servers.map(\.name))
            ) {
            case .trusted:
                break
            case .changedDuringReview:
                return .failure(CommandFailure(
                    (done.isEmpty ? "" : done.joined(separator: "\n") + "\n")
                        + "\(MCPToolPinStore.fileName) changed during review; nothing pinned. Run `rv mcp trust` again"))
            case .failed:
                return .failure(CommandFailure(
                    (done.isEmpty ? "" : done.joined(separator: "\n") + "\n")
                        + "could not pin the reviewed MCP tool definitions in \(MCPToolPinStore.fileName)"))
            }
            auditOrLog(
                AuditEvent(
                    time: Date(), kind: .mcpApproval, decision: .allowed, subject: MCPToolPinStore.fileName,
                    reason: "MCP tool definitions trusted", source: "rv mcp trust",
                    detail: ["method": method, "sha256": tools.digest, "tools": tools.names.joined(separator: ",")]),
                configDirectory: environment.configDirectory)
            done.append("pinned \(tools.names.count) MCP tool definitions; rv serves them unchanged as trusted")
            done.append(Self.restartNotice)
        }
        if let pinningSkipped { done.append(pinningSkipped) }
        return .success(done.joined(separator: "\n") + "\n" + (tools.isEmpty ? tools.waitingHint : ""))
    }

    /// Pins are read once, when `rv mcp serve` starts.
    static let restartNotice =
        "a running `rv mcp serve` keeps the pins it started with; restart your MCP host so it uses these"

    /// Tool definitions `rv mcp serve` saw that are not pinned, for the owner
    /// to review and pin exactly as shown.
    struct ToolTrustReview {
        var reviewed: [String: [String: RVMCP.JSONValue]] = [:]
        /// The verified pins the review was built on (nil: they did not
        /// verify). Trust pins nothing if the store no longer holds them.
        var expectedPins: [String: [String: String]]? = [:]
        /// The pins on disk do not verify; trusting starts them over.
        var resetsPins = false
        /// Configured servers with no pins and nothing queued for review.
        var serversWithoutPins: [String] = []
        var names: [String] = []
        var text = ""
        var summary = ""
        var digest = ""

        var isEmpty: Bool { reviewed.isEmpty && resetsPins == false }

        /// rv never pins on its own: a server's tools are queued for review
        /// only once `rv mcp serve` has listed them.
        var waitingHint: String {
            guard serversWithoutPins.isEmpty == false else { return "" }
            return "no tools of \(MCPReview.capped(serversWithoutPins.map(MCPReview.visible))) are trusted or waiting for review; "
                + "start your MCP host once so `rv mcp serve` lists them, then run `rv mcp trust` again "
                + "(a tool named with more than 64 bytes or anything but A-Z a-z 0-9 _ . - is hidden and never queued)\n"
        }
    }

    /// Every queued definition of a configured server, field by field. The
    /// pin covers the whole tool object, so the review shows every field,
    /// each as display-escaped JSON (a literal `\n` and a line break read
    /// differently); `name` is in the header line.
    static func toolTrustReview(
        _ store: MCPToolPinStore, servers: [String]
    ) -> Result<ToolTrustReview, MCPToolPinStore.LoadFailure> {
        let contents: MCPToolPinStore.Contents
        switch store.contents() {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): contents = loaded
        }
        var review = ToolTrustReview()
        review.expectedPins = contents.pins
        review.resetsPins = contents.pins == nil
        var lines: [String] = []
        var summary: [String] = []
        if review.resetsPins {
            let reset = "\(MCPToolPinStore.fileName) does not verify; trusting starts every server's tool pins over, "
                + "and tools not shown here ask until you review them"
            lines.append(reset)
            summary.append(reset)
        }
        for server in servers.sorted() {
            let queued = contents.changed[server] ?? [:]
            if queued.isEmpty, contents.pins?[server]?.isEmpty ?? true { review.serversWithoutPins.append(server) }
            for (tool, definition) in queued.sorted(by: { $0.key < $1.key }) {
                let hash = MCPToolPinStore.hash(definition)
                let state = contents.pins?[server]?[tool] == nil ? "new" : "changed"
                let name = "\(MCPReview.visible(server))/\(MCPReview.visible(tool))"
                lines.append("MCP tool \(name) (\(state)) sha256 \(hash)")
                for (key, value) in definition.objectValue?.entries ?? [] where key != "name" {
                    lines.append("    \(MCPReview.visible(key)): \(MCPReview.visible(value.canonicalText))")
                }
                summary.append("\(name) sha256 \(hash)")
                review.reviewed[server, default: [:]][tool] = definition
                review.names.append("\(server)/\(tool)")
            }
        }
        guard review.isEmpty == false else { return .success(review) }
        review.text = lines.joined(separator: "\n")
        review.summary = summary.joined(separator: "\n")
        review.digest = RVDigest.sha256Hex(Array(review.summary.utf8))
        return .success(review)
    }

    /// The `config.changed` event for trusting a file that puts servers in
    /// sandbox audit mode, or nil when every `sandbox.hosts` enforces.
    static func sandboxAuditChange(_ configuration: MCPConfiguration, sha256: String, method: String) -> AuditEvent? {
        let servers = configuration.servers.filter { $0.sandbox?.enforcement == .audit }.map(\.name)
        guard servers.isEmpty == false else { return nil }
        return ConfigChangeAudit.event(
            .configChanged, subject: "mcp.sandbox.enforcement",
            detail: [
                "setting": "mcp.sandbox.enforcement", "new": MCPSandboxEnforcement.audit.rawValue,
                "servers": ConfigChangeAudit.list(servers), "sha256": sha256, "authorized_by": "owner (\(method))",
            ],
            direction: .loosening)
    }
}

/// `rv mcp trust` signing failed inside `ConfigChangeAudit.commit`, so the
/// audit log gets its `failed` copy.
private struct MCPTrustSigningFailed: Error {}
