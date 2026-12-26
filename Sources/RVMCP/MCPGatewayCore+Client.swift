import Foundation
import RVHistory

extension MCPGatewayCore {
    // MARK: Client side

    mutating func clientMessage(_ message: JSONValue) -> [MCPGatewayOutput] {
        guard message.objectValue != nil, message["jsonrpc"]?.stringValue == "2.0" else {
            return [.toClient(Self.error(id: message["id"] ?? .null, code: -32600, message: "Invalid Request"))]
        }
        guard let method = message["method"]?.stringValue else {
            guard let id = message["id"], message["result"] != nil || message["error"] != nil else { return [] }
            return clientResponse(id: id, message)
        }
        guard let id = message["id"] else { return clientNotification(method, message["params"]) }
        switch method {
        case "initialize":
            let requested = message["params"]?["protocolVersion"]?.stringValue ?? ""
            let negotiated = Self.supportedVersions.contains(requested) ? requested : Self.upstreamVersion
            clientElicits = Self.supportsFormElicitation(message["params"]?["capabilities"]?["elicitation"])
            clientName = message["params"]?["clientInfo"]?["name"]?.stringValue.flatMap(MCPClientName.word)
            return [.toClient(Self.result(id: id, .object([
                "protocolVersion": .string(negotiated),
                "capabilities": .object(["tools": .object(["listChanged": .bool(true)])]),
                "serverInfo": .object(["name": .string("rv"), "version": .string(version)]),
                "instructions": .string(
                    "Tools are served through rv. Some calls need the user's approval; follow the tool error when that happens."),
            ])))]
        case "ping":
            return [.toClient(Self.result(id: id, .object([:])))]
        case "tools/list", "tools/call":
            // The two search tools never change, so an app isn't kept
            // waiting on its slowest server for them.
            if searchMode, method == "tools/list" { return listTools(client: id) }
            guard allSettled else {
                waiting.append(message)
                return []
            }
            return method == "tools/list" ? listTools(client: id) : callTool(client: id, params: message["params"])
        default:
            return [.toClient(Self.error(
                id: id, code: -32601, message: "Method not found: \(MCPDisplayedText.field(method))"))]
        }
    }

    /// Accept only when `action` is `accept` and `content.approve` is
    /// explicitly the JSON boolean true. An absent or non-boolean approve
    /// (`"false"`, `0`, `null`, no content at all) is a decline: an
    /// auto-answered or malformed response must not run the call. The held
    /// call's arguments are what runs; the client's content is not forwarded.
    static func elicitationAccepts(_ result: JSONValue?) -> Bool {
        guard result?["action"]?.stringValue == "accept" else { return false }
        guard let approve = result?["content"]?["approve"], case .bool(let value) = approve else { return false }
        return value
    }

    /// An empty `elicitation` object means form mode (2025-06-18); later
    /// revisions list the modes, and rv needs `form`.
    static func supportsFormElicitation(_ capability: JSONValue?) -> Bool {
        guard let object = capability?.objectValue else { return false }
        return object.isEmpty || object["form"] != nil
    }

    /// The client's answer to an `elicitation/create` rv sent.
    mutating func clientResponse(id: JSONValue, _ message: JSONValue) -> [MCPGatewayOutput] {
        guard let key = id.stringValue, let call = held.removeValue(forKey: key) else { return [] }
        if let error = message["error"] {
            // Only "method not found" means the client cannot show prompts at
            // all, so only that falls back to `rv mcp approve`. Any other
            // error (dismissed prompt, client failure) refuses: re-asking on
            // a channel that shows less would turn a no into a second try.
            guard error["code"]?.intValue == -32601 else {
                let reason = "the approval prompt failed in the client"
                return [
                    .audit(MCPCallRecord(
                        server: call.server, tool: call.tool, decision: .ask, argumentKeys: call.keys,
                        isError: true, reason: reason, outcome: .declined(approvalID: key))),
                    .toClient(Self.toolError(
                        id: call.client,
                        "rv could not get an answer to its approval prompt for \(MCPDisplayedText.field(call.server)) tool \(MCPDisplayedText.field(call.tool)); the call was not run. Do not retry unless the user asks.")),
                ]
            }
            return outOfBand(
                client: call.client, server: call.server, tool: call.tool, arguments: call.arguments, keys: call.keys,
                binding: call.binding)
        }
        let accepted = Self.elicitationAccepts(message["result"])
        guard accepted else {
            let reason = "declined by the user"
            let shownServer = MCPDisplayedText.field(call.server)
            let shownTool = MCPDisplayedText.field(call.tool)
            return [
                .audit(MCPCallRecord(
                    server: call.server, tool: call.tool, decision: .ask, argumentKeys: call.keys,
                    isError: true, reason: reason, outcome: .declined(approvalID: key))),
                .toClient(Self.toolError(
                    id: call.client,
                    "The user declined \(shownServer) tool \(shownTool) in rv's approval prompt. Do not retry unless the user asks.")),
            ]
        }
        guard phases[call.server] == .ready else {
            return unavailable(
                client: call.client, server: call.server, tool: call.tool, decision: .ask, keys: call.keys, approvalID: key)
        }
        // As `callTool`: only a tool this launch listed, whatever order the
        // inputs came in, and not past the remote's calls in flight.
        if let listed = launchListed[call.server], listed.contains(call.tool) == false {
            let exposed = prefixesTools ? call.server + Self.separator + call.tool : call.tool
            return notListedSinceRestart(
                client: call.client, server: call.server, tool: call.tool, exposed: exposed, keys: call.keys, approvalID: key)
        }
        if remoteCallsFull(call.server) {
            return tooManyRemoteCalls(
                client: call.client, server: call.server, tool: call.tool, decision: .ask, keys: call.keys, approvalID: key)
        }
        guard Self.elicitationCovers(call.arguments, shown: call.shown) else {
            return argumentsNotShown(client: call.client, server: call.server, tool: call.tool, keys: call.keys)
        }
        guard toolBinding(server: call.server, tool: call.tool) == call.binding else {
            let reason = "the tool definition changed while the approval prompt was shown"
            return [
                .audit(MCPCallRecord(
                    server: call.server, tool: call.tool, decision: .ask, argumentKeys: call.keys, isError: true,
                    reason: reason, outcome: .declined(approvalID: key))),
                .toClient(Self.toolError(
                    id: call.client,
                    "rv refused \(MCPDisplayedText.field(call.server)) tool \(MCPDisplayedText.field(call.tool)): \(reason). The call was not run.")),
            ]
        }
        // Refused as `callTool` would now: the prompt may predate a listing
        // that left an untracked tool's binding unchanged. The record closes
        // the prompt's `ask` row, as a changed binding's does.
        if let denial = hiddenRefusal(server: call.server, tool: call.tool) {
            let exposed = prefixesTools ? call.server + Self.separator + call.tool : call.tool
            return [
                .audit(MCPCallRecord(
                    server: call.server, tool: call.tool, decision: .ask, argumentKeys: call.keys, isError: true,
                    reason: denial.reason(server: call.server, tool: call.tool), outcome: .declined(approvalID: key))),
                .toClient(Self.error(id: call.client, code: -32602, message: "Unknown tool: \(MCPDisplayedText.field(exposed))")),
            ]
        }
        return forward(
            client: call.client, server: call.server, tool: call.tool, keys: call.keys,
            approval: Approval(id: key, channel: .elicitation), params: call.params)
    }

    /// Records the call, then forwards it. A call whose record cannot be
    /// written is refused: nothing reaches an upstream unaudited.
    mutating func forward(
        client: JSONValue, server: String, tool: String, keys: [String], approval: Approval?, params: JSONObject, unasked: Bool = false
    ) -> [MCPGatewayOutput] {
        let record = MCPCallRecord(
            server: server, tool: tool, decision: approval != nil || unasked ? .ask : .allow, argumentKeys: keys, isError: false,
            reason: unasked ? MCPAuditVocabulary.askRanUnasked : nil, outcome: .forwarding(grant: approval?.grant),
            client: clientName)
        guard recordForward(record) else {
            let shownServer = MCPDisplayedText.field(server)
            let shownTool = MCPDisplayedText.field(tool)
            return [
                .log("could not write the audit record for \(shownServer) tool \(shownTool); the call was not forwarded"),
                .toClient(Self.error(
                    id: client, code: -32603,
                    message: "rv could not write the audit record for \(shownServer) tool \(shownTool); the call was not run")),
            ]
        }
        let started = deadlineClock()
        let timeout = callTimeout(server)
        let id = allocate(.call(Call(
            client: client, server: server, tool: tool, keys: keys, approval: approval, started: started,
            deadline: started.addingTimeInterval(timeout),
            ceiling: started.addingTimeInterval(timeout * Self.callTimeoutCeilingFactor), ranUnasked: unasked)))
        if let token = params["_meta"]?["progressToken"] { progressTokens[id] = token }
        return [.toUpstream(server: server, message: Self.request(id: .int(id), method: "tools/call", params: .object(params)))]
    }

    mutating func clientNotification(_ method: String, _ params: JSONValue?) -> [MCPGatewayOutput] {
        guard method == "notifications/cancelled", let target = params?["requestId"] else { return [] }
        // Still waiting for the servers to start: it is never run.
        if let index = waiting.firstIndex(where: { $0["id"] == target }) {
            waiting.remove(at: index)
            return []
        }
        // A prompt still shown: its `awaiting` row ends declined, and the
        // client's prompt is withdrawn.
        if let entry = held.first(where: { $0.value.client == target }) {
            let key = entry.key, call = entry.value
            held[key] = nil
            return [
                .audit(MCPCallRecord(
                    server: call.server, tool: call.tool, decision: .ask, argumentKeys: call.keys,
                    isError: true, reason: "cancelled by client", outcome: .declined(approvalID: key))),
                .toClient(Self.notification("notifications/cancelled", .object([
                    "requestId": .string(key), "reason": .string("the tool call was cancelled"),
                ]))),
            ]
        }
        for (id, entry) in pending {
            guard case .call(let call) = entry, call.client == target else { continue }
            let server = call.server
            pending[id] = .cancelled(server: server, until: deadlineClock().addingTimeInterval(callTimeout(server)))
            progressTokens[id] = nil
            var forwarded = JSONObject()
            forwarded["requestId"] = .int(id)
            if let reason = params?["reason"] { forwarded["reason"] = reason }
            // The `.forwarding` record gets its one terminal record here; a
            // late answer is dropped.
            return [
                .audit(MCPCallRecord(
                    server: server, tool: call.tool, decision: call.policy,
                    argumentKeys: call.keys, isError: true, reason: "cancelled by client",
                    outcome: .interrupted(grant: call.approval?.grant))),
                .toUpstream(server: server, message: Self.notification("notifications/cancelled", .object(forwarded))),
            ]
        }
        return []
    }

    mutating func listTools(client: JSONValue) -> [MCPGatewayOutput] {
        if searchMode { return [.toClient(Self.result(id: client, .object(["tools": .array(Self.metaTools)])))] }
        return fanOutList(client: client, search: nil)
    }

    mutating func fanOutList(client: JSONValue, search: Search?) -> [MCPGatewayOutput] {
        let ready = order.filter { phases[$0] == .ready && leaving.contains($0) == false && isOff($0, clientName) == false }
        guard ready.isEmpty == false else {
            let empty = JSONValue.array([])
            return [.toClient(search.map { Self.searchResult(id: client, tools: [], search: $0) }
                ?? Self.result(id: client, .object(["tools": empty])))]
        }
        let fanout = nextID
        nextID += 1
        fanouts[fanout] = ListFanout(client: client, remaining: Set(ready), tools: [], search: search)
        let deadline = deadlineClock().addingTimeInterval(deadlines.list)
        return ready.map { server in
            let id = allocate(.list(fanout: fanout, server: server, deadline: deadline))
            return .toUpstream(server: server, message: Self.request(id: .int(id), method: "tools/list", params: nil))
        }
    }

    mutating func callTool(client: JSONValue, params: JSONValue?) -> [MCPGatewayOutput] {
        guard let exposed = params?["name"]?.stringValue else {
            return [.toClient(Self.error(id: client, code: -32602, message: "tools/call needs a name"))]
        }
        if searchMode, exposed == Self.searchToolName {
            let arguments = params?["arguments"]
            let terms = (arguments?["query"]?.stringValue ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            let limit = min(max(arguments?["limit"]?.intValue ?? Self.searchLimits.default, 1), Self.searchLimits.maximum)
            return fanOutList(client: client, search: Search(terms: terms, limit: limit))
        }
        if searchMode, exposed == Self.callToolName {
            let wrapped = params?["arguments"]
            guard let target = wrapped?["name"]?.stringValue, target != Self.callToolName, target != Self.searchToolName else {
                return [.toClient(Self.toolError(id: client, "rv_call_tool needs the name of a tool from rv_search_tools"))]
            }
            let arguments = wrapped?["arguments"] ?? .object([:])
            guard arguments.objectValue != nil else {
                return [.toClient(Self.toolError(id: client, "rv_call_tool arguments must be an object"))]
            }
            var unwrapped = params?.objectValue ?? JSONObject()
            unwrapped["name"] = .string(target)
            unwrapped["arguments"] = arguments
            return callTool(client: client, params: .object(unwrapped))
        }
        // Search mode is presentation-only: a direct call by exposed name takes
        // the same policy, approval, and audit path as one via rv_call_tool.
        guard let (server, tool) = route(exposed), let upstream = upstreams[server] else {
            let shown = MCPDisplayedText.field(exposed)
            return [.toClient(Self.error(id: client, code: -32602, message: "Unknown tool: \(shown)"))]
        }
        if leaving.contains(server) {
            let shown = MCPDisplayedText.field(server)
            return [
                Self.refused(.switchedOff, server: server, tool: tool, keys: [], outcome: .notRun),
                .toClient(Self.toolError(id: client, "your user removed \(shown). Do not retry.")),
            ]
        }
        if isOff(server, clientName) {
            let shown = MCPDisplayedText.field(server)
            return [
                Self.refused(.switchedOff, server: server, tool: tool, keys: [], outcome: .notRun),
                .toClient(Self.toolError(
                    id: client, "\(shown) is turned off here. Do not retry; your user can turn it on with: rv mcp \(shown) on")),
            ]
        }
        let rawArguments = params?["arguments"] ?? .object([:])
        // Exactness matters only where argument rules read the numbers. A call
        // no rule inspects forwards its original spellings (0.7, 19.99, …).
        let arguments: JSONValue
        if configuration.hasArgumentRules(server: upstream.definition, tool: tool) {
            guard let exact = rawArguments.withExactNumbers() else {
                let reason = MCPAuditVocabulary.inexactNumber
                return [
                    Self.refused(.inexactNumber, server: server, tool: tool, keys: [], outcome: .notRun),
                    .toClient(Self.toolError(id: client, "\(reason). Do not retry; ask the user if you need it.")),
                ]
            }
            arguments = exact
        } else {
            arguments = rawArguments
        }
        let keys = arguments.objectValue?.keys.sorted() ?? []
        var decision = configuration.decision(server: upstream.definition, tool: tool, arguments: arguments)
        // A tool not listed this session only exactly as the user trusted
        // it (changed, new, or unverifiable) is never called under `allow`.
        let binding = toolBinding(server: server, tool: tool)
        if decision == .allow, binding.pinStatus != .pinned { decision = .ask }
        if decision == .deny {
            let shown = MCPGatewayDenial.policy.reason(
                server: MCPDisplayedText.field(server), tool: MCPDisplayedText.field(tool))
            return [
                Self.refused(.policy, server: server, tool: tool, keys: keys, outcome: .notRun),
                .toClient(Self.toolError(id: client, "\(shown). Do not retry; ask the user if you need it.")),
            ]
        }
        // rv never lists such a name, so no call to it is meant for a tool
        // rv serves; refusing it also keeps routing on the raw name.
        guard Self.servesToolName(tool) else {
            return [
                Self.refused(.unservedToolName, server: server, tool: tool, keys: keys, outcome: .notRun),
                .toClient(Self.error(id: client, code: -32602, message: "Unknown tool: \(MCPDisplayedText.field(exposed))")),
            ]
        }
        // Not listed either: its schema names a property a client may show
        // raw, or it may and rv could not track it.
        if let denial = hiddenRefusal(server: server, tool: tool) {
            return [
                Self.refused(denial, server: server, tool: tool, keys: keys, outcome: .notRun),
                .toClient(Self.error(id: client, code: -32602, message: "Unknown tool: \(MCPDisplayedText.field(exposed))")),
            ]
        }
        guard phases[server] == .ready else {
            return unavailable(client: client, server: server, tool: tool, decision: decision, keys: keys, approvalID: nil)
        }
        if let listed = launchListed[server], listed.contains(tool) == false {
            return notListedSinceRestart(
                client: client, server: server, tool: tool, exposed: exposed, keys: keys, approvalID: nil)
        }
        if remoteCallsFull(server) {
            return tooManyRemoteCalls(client: client, server: server, tool: tool, decision: decision, keys: keys, approvalID: nil)
        }
        // Forward only what approval covers: the tool name and the exact
        // arguments that were hashed and shown, plus the client's progress
        // token. Any other top-level params field would reach the upstream
        // unshown and unhashed, including on a granted retry.
        var forwarded = JSONObject()
        forwarded["name"] = .string(tool)
        forwarded["arguments"] = arguments
        if let token = params?["_meta"]?["progressToken"] {
            forwarded["_meta"] = .object(["progressToken": token])
        }
        var approval: Approval?
        var outputs: [MCPGatewayOutput] = []
        if decision == .ask, asksPerson(server: upstream.definition, tool: tool, arguments: arguments, binding: binding) {
            let hash = arguments.canonicalHash
            switch approvals.consumeGrant(server, tool, hash, keys, binding) {
            case .granted(let id):
                approval = Approval(id: id, channel: .local)
            case .forged(let id):
                outputs.append(.event(AuditEvent(
                    time: clock(), kind: .mcpApproval, decision: .denied, subject: "\(server)/\(tool)",
                    reason: MCPAuditVocabulary.forgedGrant, source: "mcp-gateway", detail: ["approval": id])))
                let shownID = MCPDisplayedText.field(id)
                let shownServer = MCPDisplayedText.field(server)
                let shownTool = MCPDisplayedText.field(tool)
                outputs.append(.log(
                    "rejected approval \(shownID) for \(shownServer) tool \(shownTool): its grant was not signed by rv"))
            case .none:
                break
            }
            if approval == nil {
                return outputs + askUser(
                    client: client, server: server, tool: tool, params: forwarded, arguments: arguments, keys: keys,
                    binding: binding)
            }
        }
        return outputs + forward(client: client, server: server, tool: tool, keys: keys, approval: approval, params: forwarded, unasked: decision == .ask && approval == nil)
    }

    /// Elicitation when the client can show it; otherwise a pending request
    /// the user approves out of band with `rv mcp approve`.
    mutating func askUser(
        client: JSONValue, server: String, tool: String, params: JSONObject, arguments: JSONValue, keys: [String],
        binding: MCPToolBinding
    ) -> [MCPGatewayOutput] {
        if clientElicits, held.count < Self.maximumHeld {
            guard arguments.canonicalText.count <= Self.maximumElicitationArguments else {
                return argumentsNotShown(client: client, server: server, tool: tool, keys: keys)
            }
            let message = Self.elicitationMessage(
                server: server, tool: tool, arguments: arguments, note: Self.pinNote(binding.pinStatus))
            guard Self.elicitationCovers(arguments, shown: message) else {
                return argumentsNotShown(client: client, server: server, tool: tool, keys: keys)
            }
            let key = "rv-approval-\(nextID)"
            nextID += 1
            held[key] = HeldCall(
                client: client, server: server, tool: tool, params: params, arguments: arguments, keys: keys,
                binding: binding, shown: message, heldAt: deadlineClock())
            return [
                .audit(MCPCallRecord(
                    server: server, tool: tool, decision: .ask, argumentKeys: keys, isError: false,
                    reason: "awaiting approval in the client", outcome: .awaiting(approvalID: key))),
                .toClient(Self.request(id: .string(key), method: "elicitation/create", params: .object([
                    "message": .string(message),
                    "requestedSchema": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "approve": .object([
                                "type": .string("boolean"),
                                "title": .string("Allow this call once"),
                                "description": .string("rv runs only this call, with exactly these arguments."),
                            ])
                        ]),
                        "required": .array([.string("approve")]),
                    ]),
                ]))),
            ]
        }
        return outOfBand(client: client, server: server, tool: tool, arguments: arguments, keys: keys, binding: binding)
    }

    func outOfBand(
        client: JSONValue, server: String, tool: String, arguments: JSONValue, keys: [String], binding: MCPToolBinding
    ) -> [MCPGatewayOutput] {
        let note = Self.pinNote(binding.pinStatus)
        guard let ticket = approvals.request(server, tool, arguments.canonicalHash, keys, binding) else {
            let reason = "rv could not record an approval request"
            return [
                .audit(MCPCallRecord(server: server, tool: tool, decision: .ask, argumentKeys: keys, isError: true, reason: reason, outcome: .notRun)),
                .toClient(Self.toolError(id: client, reason)),
            ]
        }
        let shownServer = MCPDisplayedText.field(server)
        let shownTool = MCPDisplayedText.field(tool)
        let shownID = MCPDisplayedText.field(ticket.id)
        let text = "rv paused this call: \(shownServer) tool \(shownTool) needs the user's approval. "
            + (note.map { $0 + " " } ?? "")
            + "Ask the user to run `rv mcp approve \(shownID)` in their own terminal "
            + "(or `rv mcp approve \(shownID) --always`), then call the tool again with the same arguments."
        var outputs: [MCPGatewayOutput] = [
            .audit(MCPCallRecord(
                server: server, tool: tool, decision: .ask, argumentKeys: keys, isError: true,
                reason: "awaiting approval", outcome: .awaiting(approvalID: ticket.id))),
            .toClient(Self.toolError(id: client, text)),
        ]
        outputs += Self.codeNotice(ticket, server: shownServer, tool: shownTool).map { [.notice($0)] } ?? []
        return outputs
    }

    /// The line that tells the person which code approves this call. A
    /// retry shows the same code again; a retry this process cannot show
    /// the code for says the first one still works.
    static func codeNotice(_ ticket: MCPApprovalTicket, server: String, tool: String) -> String? {
        let shownID = MCPDisplayedText.field(ticket.id)
        if let code = ticket.code {
            return "approval \(shownID) for \(server) tool \(tool): confirmation code \(MCPDisplayedText.field(code))"
        }
        guard ticket.reused else { return nil }
        return "approval \(shownID) for \(server) tool \(tool) is still waiting: its confirmation code is the one shown when it first asked"
            + " (for a new code, run `rv mcp deny \(shownID)` and let the agent retry)"
    }

    static func elicitationMessage(server: String, tool: String, arguments: JSONValue, note: String? = nil) -> String {
        let shownServer = MCPDisplayedText.field(server)
        let shownTool = MCPDisplayedText.field(tool)
        let shownArguments = MCPDisplayedText.field(arguments.canonicalText)
        let warning = note.map { "\n" + $0 } ?? ""
        return "Should rv allow MCP server \(shownServer) to run tool \(shownTool)?\(warning)\nArguments: \(shownArguments)"
    }

    /// Why a tool the policy allows still asks, or nil when it is pinned.
    /// rv's own text: it never contains the `\nArguments: ` marker.
    static func pinNote(_ status: MCPToolPinStatus) -> String? {
        switch status {
        case .pinned: nil
        case .changed:
            "Its definition changed since the user trusted it; `rv mcp trust` reviews and pins it."
        case .new: "The user has not trusted its definition yet; `rv mcp trust` reviews and pins it."
        case .unverified: "rv could not check it against the tool definitions the user trusted."
        }
    }

    /// The whole listed description of a tool that is not pinned. Such a
    /// tool is listed with only its name, this marker and an empty object
    /// schema (`exposedTool`).
    static func pinMarker(_ status: MCPToolPinStatus) -> String? {
        let hidden = "its description and parameters are hidden until the user runs `rv mcp trust`; every call needs the user's approval. "
            + "Don't guess its arguments: ask the user to run `rv mcp trust`, then restart this MCP client]"
        return switch status {
        case .pinned: nil
        case .changed: "[rv: this tool changed since the user trusted it; " + hidden
        case .new: "[rv: this tool is not yet trusted by the user; " + hidden
        case .unverified: "[rv: rv could not check this tool against the tools the user trusted; " + hidden
        }
    }

    /// The tool against the pins. Pinned only when every listing this
    /// session matched its pin. A tool not listed this session cannot be
    /// checked, so it is unverified.
    func pinStatus(server: String, tool: String) -> MCPToolPinStatus {
        guard pinning.enforced, acceptsDayToDay == false else { return .pinned }
        guard let pins, let seen = observed[server]?[tool] else { return .unverified }
        guard let pinned = pins[server]?[tool] else { return .new }
        guard tainted.contains(server + "\0" + tool) == false, pinned == seen else { return .changed }
        return .pinned
    }

    /// What an approval for this tool is bound to right now.
    func toolBinding(server: String, tool: String) -> MCPToolBinding {
        MCPToolBinding(definitionHash: observed[server]?[tool] ?? "", pinStatus: pinStatus(server: server, tool: tool))
    }

    /// True only when `shown` carries the arguments that would run, in full.
    /// A prefix, with or without an ellipsis, is not enough. The comparison
    /// is the escaped text the person is shown.
    static func elicitationCovers(_ arguments: JSONValue, shown: String) -> Bool {
        let marker = "\nArguments: "
        guard let range = shown.range(of: marker) else { return false }
        return shown[range.upperBound...] == MCPDisplayedText.field(arguments.canonicalText)
    }

    func argumentsNotShown(
        client: JSONValue, server: String, tool: String, keys: [String]
    ) -> [MCPGatewayOutput] {
        let reason = "approval prompt did not include the full arguments"
        return [
            .audit(MCPCallRecord(
                server: server, tool: tool, decision: .ask, argumentKeys: keys, isError: true, reason: reason,
                outcome: .notRun)),
            .toClient(Self.toolError(
                id: client,
                "rv refused \(MCPDisplayedText.field(server)) tool \(MCPDisplayedText.field(tool)): the approval prompt did not include the full arguments. The call was not run.")),
        ]
    }

    /// A call whose server is not ready. Nothing is forwarded: a prompt the
    /// user accepted (`approvalID`) ends declined, any other call `notRun`.
    func unavailable(
        client: JSONValue, server: String, tool: String, decision: MCPToolDecision, keys: [String],
        approvalID: String?
    ) -> [MCPGatewayOutput] {
        if case .restarting(let why, _)? = phases[server] {
            return restarting(
                client: client, server: server, tool: tool, decision: decision, keys: keys, approvalID: approvalID, reason: why)
        }
        let reason: String
        if case .failed(let why)? = phases[server] { reason = why } else { reason = "not ready" }
        return [
            .audit(MCPCallRecord(
                server: server, tool: tool, decision: decision == .ask ? .ask : .allow, argumentKeys: keys, isError: true,
                reason: "upstream unavailable: \(reason)", outcome: Self.notForwarded(approvalID))),
            .toClient(Self.error(id: client, code: -32603, message: "MCP server \(server) is unavailable: \(reason)")),
        ]
    }

    /// The audit record of a call the gateway refused on its own. Every such
    /// record is made here, so its reason is one `AuditReasonCode` knows.
    static func refused(
        _ denial: MCPGatewayDenial, server: String, tool: String, keys: [String], outcome: MCPCallRecord.Outcome
    ) -> MCPGatewayOutput {
        .audit(MCPCallRecord(
            server: server, tool: tool, decision: .deny, argumentKeys: keys, isError: true,
            reason: denial.reason(server: server, tool: tool), outcome: outcome))
    }

    /// A call to a tool the server's current launch has not listed since rv
    /// started it again: refused, never forwarded, until a listing of this
    /// launch names it.
    /// A prompt the user accepted (`approvalID`) ends declined; any other
    /// call `notRun`.
    func notListedSinceRestart(
        client: JSONValue, server: String, tool: String, exposed: String, keys: [String], approvalID: String?
    ) -> [MCPGatewayOutput] {
        [
            Self.refused(.notListedSinceRestart, server: server, tool: tool, keys: keys, outcome: Self.notForwarded(approvalID)),
            .toClient(Self.error(
                id: client, code: -32602,
                message: "Unknown tool: \(MCPDisplayedText.field(exposed)). MCP server \(MCPDisplayedText.field(server)) "
                    + "did not list it after rv restarted it; the call was not run.")),
        ]
    }

    /// How many calls one remote server may have in flight. Each holds an
    /// HTTP request open (on Linux a connection and a session of its own),
    /// so a server that takes calls and never answers cannot make rv hold
    /// more; local servers are not limited.
    static let maximumRemoteCallsInFlight = 64

    /// Whether `server` is remote and already has
    /// `maximumRemoteCallsInFlight` calls forwarded and unanswered.
    func remoteCallsFull(_ server: String) -> Bool {
        guard upstreams[server]?.definition.remote != nil else { return false }
        var count = 0
        for entry in pending.values {
            guard case .call(let call) = entry, call.server == server else { continue }
            count += 1
            if count >= Self.maximumRemoteCallsInFlight { return true }
        }
        return false
    }

    /// A call past its remote's calls in flight: not sent, and nothing in
    /// flight is touched. A prompt the user accepted (`approvalID`) ends
    /// declined; any other call `notRun`.
    func tooManyRemoteCalls(
        client: JSONValue, server: String, tool: String, decision: MCPToolDecision, keys: [String], approvalID: String?
    ) -> [MCPGatewayOutput] {
        let limit = Self.maximumRemoteCallsInFlight
        return [
            .audit(MCPCallRecord(
                server: server, tool: tool, decision: decision == .ask ? .ask : .allow, argumentKeys: keys, isError: true,
                reason: "\(limit) calls to this server are already in flight", outcome: Self.notForwarded(approvalID))),
            .toClient(Self.error(
                id: client, code: -32603,
                message: "MCP server \(MCPDisplayedText.field(server)) already has \(limit) calls in flight, the most rv "
                    + "sends a remote server at once; the call was not run. Try it again once one of them has finished.")),
        ]
    }

    /// A request rv did not send to `server`. A call ends not run (an
    /// approved one declined, its approval spent), with its error to the
    /// client; a listing page fails as an unanswered page does; a ping is
    /// dropped with no verdict. An `initialize` is left to its own
    /// deadline, which fails closed.
    mutating func upstreamUnsent(_ server: String, id: JSONValue) -> [MCPGatewayOutput] {
        guard let key = id.intValue, let entry = pending[key] else { return [] }
        switch entry {
        case .call(let call) where call.server == server:
            pending[key] = nil
            progressTokens[key] = nil
            let reason = "not sent: MCP server \(MCPDisplayedText.field(server)) has its most requests in flight"
            // An approved call keeps its approval id on its last row; the
            // approval is spent.
            let spent = call.approval == nil ? "" : " Its approval was used up, so it must be approved again."
            return [
                .audit(MCPCallRecord(
                    server: server, tool: call.tool, decision: call.policy, argumentKeys: call.keys,
                    isError: true, reason: reason, outcome: Self.notForwarded(call.approval?.id))),
                .toClient(Self.error(
                    id: call.client, code: -32603,
                    message: "MCP server \(MCPDisplayedText.field(server)) has too many requests in flight; tool "
                        + "\(MCPDisplayedText.field(call.tool)) was not run. Try it again once some have finished." + spent)),
            ]
        case .ping(let owner, _) where owner == server:
            // Not sent, so not unanswered: no verdict that the server hung.
            pending[key] = nil
            return [.log("MCP server \(MCPDisplayedText.field(server)) has too many requests in flight to be pinged; "
                + "it is not judged hung")]
        case .list(let fanout, let owner, _) where owner == server:
            pending[key] = nil
            return listPage(fanout: fanout, server: server, message: .null, failure: "has too many requests in flight to list tools")
        default:
            return []
        }
    }

    /// The outcome of a call that never went upstream: declined with its
    /// prompt's approval id, or `notRun` when nothing was asked.
    static func notForwarded(_ approvalID: String?) -> MCPCallRecord.Outcome {
        approvalID.map { .declined(approvalID: $0) } ?? .notRun
    }

    /// Longest configured `<server>__` prefix. A tie (two exposed names that
    /// cannot be told apart) or no match is an unknown tool.
    func route(_ exposed: String) -> (server: String, tool: String)? {
        guard prefixesTools else { return order.first.map { ($0, exposed) } }
        let matches: [(server: String, tool: String)] = order.compactMap { server in
            let prefix = server + Self.separator
            guard exposed.hasPrefix(prefix) else { return nil }
            let tool = String(exposed.dropFirst(prefix.count))
            guard tool.isEmpty == false, upstreams[server] != nil else { return nil }
            return (server, tool)
        }
        guard let longest = matches.map(\.server.count).max() else { return nil }
        let best = matches.filter { $0.server.count == longest }
        guard best.count == 1 else { return nil }
        return best[0]
    }
}
