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

/// `rv mcp approve`: one pending call, once or always, after the owner proves presence.
extension MCPRun {
    /// Grants one pending call; `always` also adds the tool to the server's allow list.
    /// The person approving must prove presence first, so an agent's shell cannot approve.
    static func approve(id: String, always: Bool, environment: MCPEnvironment) async -> Result<String, CommandFailure> {
        if environment.approvalSigning.custodyIsSameUser { return .failure(CommandFailure(MCPPlatformSupport.approvalsUnavailable)) }
        let store = environment.approvals
        guard let request = store.pending().first(where: { $0.id == id }) else {
            return .failure("no pending MCP approval has id \(MCPReview.reviewField(id)) (see `rv mcp pending`)")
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
            : MCPReview.displayedArgumentKeys(request.argumentKeys)
        let reason = "rv: approve \(MCPReview.reviewField(request.server)) tool \(MCPReview.reviewField(request.tool)) "
            + MCPReview.pinWarning(request.binding)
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
        let shown = "\(MCPReview.reviewField(request.server)) \(MCPReview.reviewField(request.tool))"
        let untrusted = "its tool definition is not trusted (\(MCPReview.pinStatusText(request.binding.pinStatus)))"
        if always, pinAsks {
            return .success(policyAllows
                ? "approved \(shown) once; mcp.json already allows it: it asks because \(untrusted). Run `rv mcp trust` to review and pin it\n"
                : "approved \(shown) once and added it to its allow list in mcp.json; it still asks because \(untrusted). Run `rv mcp trust` to review and pin it\n")
        }
        return .success(always
            ? "approved \(shown) always (added to its allow list in mcp.json)\n"
            : "approved \(shown) once; the agent can retry the same call\n")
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
            return .failure("mcp.json no longer defines \(MCPReview.reviewField(request.server))")
        }
        if configuration.hasArgumentRules(server: configuration.servers[index], tool: request.tool) {
            return .failure(
                "\(MCPReview.reviewField(request.tool)) has argument rules, so allowing it always would not cover every call; approve it once or edit the rule")
        }
        var tools = configuration.servers[index].tools
        tools.ask.removeAll { $0 == request.tool }
        if tools.allow.contains(request.tool) == false { tools.allow.append(request.tool) }
        configuration.servers[index].tools = tools
        if let organization = configuration.organizationDecision(server: request.server, tool: request.tool),
            organization != .allow
        {
            return .failure(
                "organization policy says \(organization.rawValue) for \(MCPReview.reviewField(request.server))/\(MCPReview.reviewField(request.tool)); approve it once instead")
        }
        if configuration.decision(server: configuration.servers[index], tool: request.tool) != .allow {
            return .failure(
                "\(MCPReview.reviewField(request.tool)) still matches an ask or deny rule in mcp.json; edit that rule instead")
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
}
