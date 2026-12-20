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


extension MCPRun {
    struct PendingRow: Encodable, Equatable {
        var id: String
        var server: String
        var tool: String
        var argumentKeys: [String]
        /// False when the stored names are not the names inside the key MAC.
        var argumentKeysBound: Bool
        var requestedAt: Date
    }

    static func pendingRows(_ store: MCPApprovalStore) -> [PendingRow] {
        store.pending().map { request in
            let bound = store.argumentKeysAreBound(request)
            return PendingRow(
                id: request.id, server: request.server, tool: request.tool,
                argumentKeys: bound ? request.argumentKeys : [], argumentKeysBound: bound,
                requestedAt: request.requestedAt)
        }
    }

    static func pendingText(_ rows: [PendingRow]) -> String {
        guard rows.isEmpty == false else { return "no MCP tool calls are waiting for approval\n" }
        let formatter = ISO8601DateFormatter()
        let lines = rows.map { row in
            let keys: String
            if row.argumentKeysBound == false {
                keys = "arguments changed outside rv"
            } else if row.argumentKeys.isEmpty {
                keys = "no arguments"
            } else {
                keys = "arguments " + displayedArgumentKeys(row.argumentKeys)
            }
            return "\(reviewField(row.id))  \(reviewField(row.server)) \(reviewField(row.tool))  \(keys)  \(formatter.string(from: row.requestedAt))"
        }
        return (lines + [
            "approve in your own terminal with `rv mcp approve <id>` (once) or `--always`; refuse with `rv mcp deny <id>`",
            "approving needs you present: \(OwnerAuthWording.method). A pseudo-terminal cannot approve",
            "the confirmation code is in the terminal where the agent runs; an agent retry keeps the same code",
        ])
            .joined(separator: "\n") + "\n"
    }

    /// Grants one pending call; `always` also adds the tool to the server's allow list.
    /// The person approving must prove presence first, so an agent's shell cannot approve.
    static func approve(id: String, always: Bool, environment: MCPEnvironment) async -> Result<String, CommandFailure> {
        if environment.approvalSigning.custodyIsSameUser { return .failure(CommandFailure(MCPPlatformSupport.approvalsUnavailable)) }
        let store = environment.approvals
        guard let request = store.pending().first(where: { $0.id == id }) else {
            return .failure("no pending MCP approval has id \(reviewField(id)) (see `rv mcp pending`)")
        }
        // A tool that asks because its definition is not trusted keeps
        // asking whatever mcp.json says; `rv mcp trust` is what pins it.
        let pinAsks = request.binding.pinStatus != .pinned
        var allowed: MCPConfiguration?
        var policyAllows = false
        if always {
            policyAllows = pinAsks && policyAllowsAlready(request, environment: environment)
            if policyAllows == false {
                switch allowListed(request, environment: environment) {
                case .failure(let failure): return .failure(failure)
                case .success(let result): allowed = result
                }
            }
        }
        guard store.argumentKeysAreBound(request) else {
            return .failure("the approval changed while you reviewed it; nothing was signed")
        }
        let shownKeys = request.argumentKeys.isEmpty
            ? "no arguments"
            : displayedArgumentKeys(request.argumentKeys)
        let reason = "rv: approve \(reviewField(request.server)) tool \(reviewField(request.tool)) "
            + pinWarning(request.binding)
            + "arguments \(request.argumentsHash) keys \(shownKeys) "
            + (always && policyAllows == false ? "always" : "once")
        let codeChecked = Mutex(false)
        let outcome = await environment.presence.confirm(reason, .printedCode { typed in
            let ok = store.verifyCode(id: id, typed: typed)
            if ok { codeChecked.withLock { $0 = true } }
            return ok
        })
        guard case .confirmed(let method) = outcome else {
            let refusal = if case .refused(let why) = outcome { why } else { "not confirmed" }
            audit(request, decision: .denied, reason: "user presence not confirmed: \(refusal)", method: nil,
                  always: always, configDirectory: environment.configDirectory)
            return .failure(CommandFailure("not approved: \(refusal)"))
        }
        guard codeChecked.withLock({ $0 }) else {
            audit(request, decision: .denied, reason: "confirmation code was not checked", method: method,
                  always: always, configDirectory: environment.configDirectory)
            return .failure("not approved: confirmation code was not checked")
        }
        guard store.grant(
            id: id, server: request.server, tool: request.tool, argumentsHash: request.argumentsHash,
            argumentKeys: request.argumentKeys, binding: request.binding
        ) != nil else {
            audit(request, decision: .denied, reason: "approval changed before it was signed", method: method,
                  always: always, configDirectory: environment.configDirectory)
            return .failure("the approval changed while you reviewed it; nothing was signed")
        }
        if let configuration = allowed {
            if case .failure(let error) = configuration.write(configDirectory: environment.configDirectory, signing: environment.approvalSigning) {
                _ = store.remove(id: id)
                return .failure(CommandFailure(error.message))
            }
            guard fileMatches(configuration, configDirectory: environment.configDirectory) else {
                _ = store.remove(id: id)
                return .failure("mcp.json changed while it was being signed")
            }
        }
        audit(request, decision: .allowed, reason: nil, method: method, always: always && policyAllows == false,
              configDirectory: environment.configDirectory)
        let shown = "\(reviewField(request.server)) \(reviewField(request.tool))"
        let untrusted = "its tool definition is not trusted (\(pinStatusText(request.binding.pinStatus)))"
        if always, pinAsks {
            return .success(policyAllows
                ? "approved \(shown) once; mcp.json already allows it: it asks because \(untrusted). Run `rv mcp trust` to review and pin it\n"
                : "approved \(shown) once and added it to its allow list in mcp.json; it still asks because \(untrusted). Run `rv mcp trust` to review and pin it\n")
        }
        return .success(always
            ? "approved \(shown) always (added to its allow list in mcp.json)\n"
            : "approved \(shown) once; the agent can retry the same call\n")
    }

    /// The approval prompt's note for a tool that asks because of pinning.
    static func pinWarning(_ binding: MCPToolBinding) -> String {
        switch binding.pinStatus {
        case .pinned: ""
        case .changed, .new:
            "(\(pinStatusText(binding.pinStatus)); definition sha256 \(binding.definitionHash.isEmpty ? "unknown" : binding.definitionHash)) "
        case .unverified: "(\(pinStatusText(binding.pinStatus))) "
        }
    }

    static func pinStatusText(_ status: MCPToolPinStatus) -> String {
        switch status {
        case .pinned: "trusted"
        case .changed: "CHANGED since you trusted it"
        case .new: "not yet trusted"
        case .unverified: "not checked against your trusted tools"
        }
    }

    /// Whether mcp.json already allows the request's tool, so only pinning asks.
    static func policyAllowsAlready(_ request: MCPApprovalRequest, environment: MCPEnvironment) -> Bool {
        guard case .success(let bound) = boundConfiguration(environment), bound.integrity.problem == nil,
            let server = bound.configuration.servers.first(where: { $0.name == request.server })
        else { return false }
        return bound.configuration.decision(server: server, tool: request.tool) == .allow
    }

    /// mcp.json with the request's tool moved to the allow list.
    /// The configuration is the bytes verified before the keychain prompt, not a later read.
    /// Signing happens at write time through the environment's signing
    /// handle, so no key is fetched before the person confirms presence.
    static func allowListed(
        _ request: MCPApprovalRequest, environment: MCPEnvironment
    ) -> Result<MCPConfiguration, CommandFailure> {
        let bound: MCPBoundConfiguration
        switch boundConfiguration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): bound = loaded
        }
        if let problem = bound.integrity.problem { return .failure(CommandFailure(problem)) }
        var configuration = bound.configuration
        guard let index = configuration.servers.firstIndex(where: { $0.name == request.server }) else {
            return .failure("mcp.json no longer defines \(reviewField(request.server))")
        }
        if configuration.hasArgumentRules(server: configuration.servers[index], tool: request.tool) {
            return .failure(
                "\(reviewField(request.tool)) has argument rules, so allowing it always would not cover every call; approve it once or edit the rule")
        }
        var tools = configuration.servers[index].tools
        tools.ask.removeAll { $0 == request.tool }
        if tools.allow.contains(request.tool) == false { tools.allow.append(request.tool) }
        configuration.servers[index].tools = tools
        if let organization = configuration.organizationDecision(server: request.server, tool: request.tool),
            organization != .allow
        {
            return .failure(
                "organization policy says \(organization.rawValue) for \(reviewField(request.server))/\(reviewField(request.tool)); approve it once instead")
        }
        if configuration.decision(server: configuration.servers[index], tool: request.tool) != .allow {
            return .failure(
                "\(reviewField(request.tool)) still matches an ask or deny rule in mcp.json; edit that rule instead")
        }
        return .success(configuration)
    }

    static func audit(
        _ request: MCPApprovalRequest, decision: AuditDecision, reason: String?, method: String?, always: Bool,
        configDirectory: URL
    ) {
        var detail = ["approval": request.id, "always": always ? "true" : "false"]
        if let method { detail["method"] = method }
        auditOrLog(
            AuditEvent(
                time: Date(), kind: .mcpApproval, decision: decision, subject: "\(request.server)/\(request.tool)",
                reason: reason, source: MCPAuditVocabulary.approveSource, detail: detail),
            configDirectory: configDirectory)
    }

    /// Why a signing operation failed, in the operator's terms. The key
    /// lives in the approvals custodian; when it cannot be reached,
    /// approvals stay disabled and the message says so.
    static func signingFailureText(status: MCPApprovalKeyStatus) -> String {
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

    /// True when this process has a controlling terminal: `/dev/tty`
    /// opens and is a tty. An agent's shell usually has none.
    static func controllingTerminalExists() -> Bool {
        let fd = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return isatty(fd) == 1
    }

    /// The one-line refusal, and its one fix, for a command that needs the
    /// person at a terminal when this process has none. Checked before
    /// anything is read or any key is used, so nothing waits on a prompt
    /// (Touch ID included) that no one at a terminal asked for.
    static func needsTerminal(_ subcommand: String, _ nothing: String) -> CommandFailure {
        let command = "\(CommandVocabulary.Command.mcp.invocation) \(subcommand)"
        return CommandFailure(
            "\(CommandVocabulary.Glyph.stopped.rawValue) needs you at your own terminal, and this process has no terminal; \(nothing)\n"
                + "\(CommandVocabulary.Glyph.next.rawValue) \(command)")
    }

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
            if let refusal = placeholderSigningRefusal(configuration, secrets: secrets) {
                return .failure(CommandFailure(refusal))
            }
            review = trustReview(configuration, secrets: secrets) + "\nsha256 \(digest)"
            guard review.contains("sha256 \(digest)"), trustReviewShowsEveryLiteral(configuration, review) else {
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
                return .failure(CommandFailure(Self.signingFailureText(status: environment.approvalSigning.status())))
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
            return "no tools of \(MCPRun.capped(serversWithoutPins.map(MCPRun.visible))) are trusted or waiting for review; "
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
                let name = "\(visible(server))/\(visible(tool))"
                lines.append("MCP tool \(name) (\(state)) sha256 \(hash)")
                for (key, value) in definition.objectValue?.entries ?? [] where key != "name" {
                    lines.append("    \(visible(key)): \(visible(value.canonicalText))")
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

    /// `secrets` is secrets.json as it reads now: it only says which
    /// variables a placeholder sets and where its real value goes.
    static func trustReview(
        _ configuration: MCPConfiguration,
        secrets: Result<SecretsConfiguration, SecretsConfigurationError> = .success(.empty)
    ) -> String {
        var lines = [
            "mcp.json: default deny for tools without a rule",
            "  unlisted tools deny; local servers need a sandbox; network only through sandbox.hosts",
        ]
        if configuration.toolMode == .search {
            lines.append("  tool mode search: clients see only rv_search_tools and rv_call_tool")
        }
        for server in configuration.servers {
            var rules: [String] = []
            if let remote = server.remote {
                let transport = remote.transport == .sse ? "legacy SSE" : "streamable HTTP"
                let redacted = MCPRedaction.url(remote.url.absoluteString)
                let shown = redacted.leaked ? "\(redacted.display) (credential-like part hidden)" : remote.url.absoluteString
                lines.append("  \(reviewField(server.name)): \(visible(shown)) (remote, \(transport))")
                for name in remote.headers.keys.sorted() {
                    let value = remote.headers[name] ?? ""
                    lines.append("    \(name): \(visible(value))")
                    let secrets = MCPSecretReference.names(in: value) ?? []
                    if secrets.isEmpty == false {
                        lines.append("    \(name) → secret \(secrets.map(visible).joined(separator: ", "))")
                    }
                }
            } else {
                lines.append("  \(reviewField(server.name)): \(quotedReviewFields([server.command] + server.args))")
                lines.append("    command: \(visible(server.command))")
                for arg in server.args {
                    lines.append("    argument: \(visible(arg))")
                }
            }
            if let description = server.description {
                lines.append("    description: \(visible(description))")
            }
            for name in server.environment.keys.sorted() {
                lines.append("    \(name)=\(visible(server.environment[name] ?? ""))")
            }
            for variable in server.secrets.keys.sorted() {
                lines.append("    \(variable) → secret \(visible(server.secrets[variable] ?? ""))")
            }
            lines += placeholderLines(server, secrets: secrets)
            lines += bindingLines(server, indent: "    ")
            let tools = server.tools
            if tools.allow.isEmpty == false { rules.append("allow " + tools.allow.map(visible).joined(separator: ", ")) }
            if tools.ask.isEmpty == false { rules.append("ask " + tools.ask.map(visible).joined(separator: ", ")) }
            if tools.deny.isEmpty == false { rules.append("deny " + tools.deny.map(visible).joined(separator: ", ")) }
            for glob in tools.allow { lines.append("    allow \(visible(glob))") }
            for glob in tools.ask { lines.append("    ask \(visible(glob))") }
            for glob in tools.deny { lines.append("    deny \(visible(glob))") }
            for ruled in tools.rules { rules.append("\(ruled.decision.rawValue) \(visible(ruled.rule.summary))") }
            rules.append("other tools deny")
            if let sandbox = server.sandbox {
                for path in sandbox.writable {
                    lines.append("    writable: \(visible(path))")
                }
                if sandbox.hosts.isEmpty == false {
                    rules.append("network only to " + sandbox.hosts.map(visible).joined(separator: ", "))
                    for host in sandbox.hosts { lines.append("    host \(visible(host))") }
                    lines += allowedIPLines(sandbox)
                    if sandbox.allowedIPs.isEmpty == false {
                        rules.append(
                            "private networks for " + sandbox.allowedIPs.keys.sorted().map(visible).joined(separator: ", ")
                                + " (loosens public-only)")
                    }
                    if sandbox.enforcement == .audit {
                        rules.append("audit: other hosts are allowed and logged")
                        lines.append("    sandbox enforcement audit")
                    }
                } else if sandbox.network == false {
                    rules.append("no network")
                }
            } else if server.remote == nil {
                rules.append("no sandbox")
            }
            if server.remote == nil { lines += sandboxLines(server, indent: "    ") }
            if rules.isEmpty == false { lines.append("    " + rules.joined(separator: " · ")) }
        }
        if configuration.direct.isEmpty == false {
            lines.append("  direct: " + quotedReviewFields(configuration.direct))
        }
        if configuration.blocked.isEmpty == false {
            lines.append("  blocked: " + quotedReviewFields(configuration.blocked))
        }
        return lines.joined(separator: "\n")
    }

    /// Each placeholder a server gets, then what it sets and where the real
    /// value goes: the server holds only the placeholder.
    static func placeholderLines(
        _ server: MCPServerDefinition, secrets: Result<SecretsConfiguration, SecretsConfigurationError>
    ) -> [String] {
        server.placeholders.flatMap { name -> [String] in
            ["    placeholder \(visible(name))", "      " + placeholderDetail(name, secrets: secrets)]
        }
    }

    private static func placeholderDetail(
        _ name: String, secrets: Result<SecretsConfiguration, SecretsConfigurationError>
    ) -> String {
        guard case .success(let loaded) = secrets else { return "secrets.json unreadable: variables and upstream unknown" }
        guard let secret = loaded.secret(named: name) else { return "not defined in secrets.json: serve refuses this server" }
        guard let upstream = MCPPlaceholderPlanning.upstream(secret) else {
            return "environment delivery: serve refuses this server"
        }
        if SecretPlaceholderBroker.isHostEnvironmentSourced(secret) {
            return "read from rv's own environment: serve refuses this server"
        }
        let variables = secret.stagedVariables.map(visible).joined(separator: ", ")
        return "sets \(variables) · real value only to \(visible(MCPPlaceholderPlanning.origin(upstream)))"
    }

    /// Why `rv mcp trust` signs nothing: the signature covers mcp.json, not
    /// secrets.json, so a review that cannot say where a placeholder's real
    /// value goes is not one to sign.
    static func placeholderSigningRefusal(
        _ configuration: MCPConfiguration, secrets: Result<SecretsConfiguration, SecretsConfigurationError>
    ) -> String? {
        for server in configuration.servers where server.placeholders.isEmpty == false {
            guard case .success(let loaded) = secrets else {
                return "secrets.json cannot be read, so the review cannot say where \(visible(server.name))'s "
                    + "placeholders go; nothing signed"
            }
            for name in server.placeholders where loaded.secret(named: name) == nil {
                return "secrets.json does not define placeholder \(visible(name)) of \(visible(server.name)); nothing signed"
            }
        }
        return nil
    }

    /// One stderr line per placeholder of a server once it runs bound: the
    /// secret, the variables it set and the upstream that gets the value,
    /// from the definitions its lease staged.
    static func placeholderBindingLog(server: String, definitions: [SecretDefinition]) -> [String] {
        let staged = SecretsConfiguration(secrets: definitions)
        return definitions.map { definition in
            "MCP server \(visible(server)): placeholder \(visible(definition.name)) "
                + placeholderDetail(definition.name, secrets: .success(staged))
        }
    }
}


/// `rv mcp trust` signing failed inside `ConfigChangeAudit.commit`, so the
/// audit log gets its `failed` copy.
private struct MCPTrustSigningFailed: Error {}
