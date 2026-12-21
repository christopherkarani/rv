import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVIsolation

/// Day to day (Chris, 21 Dec 2026): a tool of a server the owner approved
/// runs under that server's rules with no second approval of its wording.
/// Agents get the wording first seen; a server that changes it later does
/// not change what they read until the person takes the new one.
extension MCPGatewayCore {
    /// Whether accepted wording stands in for signed pins: only for the
    /// owner's own mcp.json, trusted by rv, with no organization over it.
    var acceptsDayToDay: Bool {
        pinning.accepting != nil && configuration.askRoute == .runAndLog && configuration.untrusted == false
            && configuration.managed == nil
    }

    /// Accepts tools seen for the first time, and records (once per
    /// definition, within the change-event budget) those whose server now
    /// words them differently.
    mutating func accept(_ listed: [String: JSONValue], upstream: Upstream) -> [MCPGatewayOutput] {
        let server = upstream.definition.name
        var fresh: [String: JSONValue] = [:]
        var changed: [String: JSONValue] = [:]
        for (tool, definition) in listed where configuration.decision(server: upstream.definition, tool: tool) != .deny {
            guard let kept = accepted[server]?[tool] else {
                fresh[tool] = definition
                continue
            }
            if kept != definition { changed[tool] = definition }
        }
        accepted[server, default: [:]].merge(fresh) { kept, _ in kept }
        pinning.accepting?.record(server, fresh, changed)
        var outputs: [MCPGatewayOutput] = []
        for (tool, definition) in changed.sorted(by: { $0.key < $1.key }) {
            let hash = MCPToolPinStore.hash(definition)
            guard eventedChanges[server]?.contains(tool + "\0" + hash) != true,
                changeEvents[server, default: 0] < Self.maximumChangeEvents
            else { continue }
            eventedChanges[server, default: []].insert(tool + "\0" + hash)
            changeEvents[server, default: 0] += 1
            outputs.append(.event(AuditEvent(
                time: clock(), kind: .mcpToolChanged, decision: .allowed, subject: "\(server)/\(tool)",
                reason: "the server words this tool differently now; agents keep the wording you accepted",
                source: "mcp-gateway", detail: ["server": server, "tool": tool, "status": "changed", "sha256": hash])))
        }
        return outputs
    }

    /// `tool` as the person's agents read it.
    func acceptedWording(_ tool: JSONValue, server: String) -> JSONValue {
        guard acceptsDayToDay, let name = tool["name"]?.stringValue, let kept = accepted[server]?[name] else { return tool }
        return kept
    }
}
