/// How an `ask` call is answered (`MCPAskRoute`). Chris, 21 Dec 2026: day
/// to day the owner's own `ask` runs and is logged; `deny` still refuses.
extension MCPGatewayCore {
    /// Whether this `ask` call waits for a person. A tool not listed this
    /// session exactly as the user trusted it always does (its `allow` was
    /// raised to `ask` for that), as does an ask the configuration routes
    /// to a person (`MCPConfiguration.asksPerson`).
    func asksPerson(
        server: MCPServerDefinition, tool: String, arguments: JSONValue, binding: MCPToolBinding
    ) -> Bool {
        binding.pinStatus != .pinned || configuration.asksPerson(server: server, tool: tool, arguments: arguments)
    }
}

extension MCPGatewayCore.Call {
    /// The policy the call is recorded under: `ask` when a person approved
    /// it or it ran unasked (`MCPAskRoute.runAndLog`), else `allow`.
    var policy: MCPToolDecision { approval != nil || ranUnasked ? .ask : .allow }
}
