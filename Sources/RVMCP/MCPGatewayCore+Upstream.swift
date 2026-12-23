import Foundation
import RVHistory

extension MCPGatewayCore {
    // MARK: Upstream side

    mutating func upstreamMessage(_ server: String, _ message: JSONValue) -> [MCPGatewayOutput] {
        guard upstreams[server] != nil else { return [] }
        if let method = message["method"]?.stringValue {
            if let id = message["id"] {
                let reply = method == "ping"
                    ? Self.result(id: id, .object([:]))
                    : Self.error(id: id, code: -32601, message: "rv gateway does not support \(method)")
                return [.toUpstream(server: server, message: reply)]
            }
            switch method {
            case "notifications/tools/list_changed":
                return [.toClient(Self.notification(method, nil))]
            case "notifications/progress":
                return progress(from: server, message["params"]).map { [.toClient($0)] } ?? []
            default:
                return []
            }
        }
        guard let id = message["id"]?.intValue, let entry = pending[id] else { return [] }
        // A pending request belongs to one upstream. A reply from another does
        // not consume it: request IDs are sequential, so any upstream could
        // otherwise race a forged result for a peer's tool call.
        if let owner = entry.owner, owner != server {
            return [.log("MCP server \(server) answered request \(id) owned by \(owner); ignoring")]
        }
        pending.removeValue(forKey: id)
        progressTokens[id] = nil
        switch entry {
        case .initialize:
            if message["result"]?.objectValue != nil {
                let initialized = MCPGatewayOutput.toUpstream(
                    server: server, message: Self.notification("notifications/initialized", nil))
                // Relaunched: listed again before any call reaches it.
                if case .restarting(_, .relisting)? = phases[server] { return [initialized] + relist(server) }
                phases[server] = .ready
                everReady.insert(server)
                signedOut.remove(server)
                return [initialized] + releaseWaiting()
            }
            let raw = message["error"]?["message"]?.stringValue ?? "initialize failed"
            if upstreams[server]?.definition.remote != nil, raw.contains(MCPRemoteUpstream.refusedCredentials) {
                signedOut.insert(server)
            }
            let reason = MCPCallRecord.bounded(
                MCPDisplayedText.field(scrubText(raw, for: server)), Self.maximumInitializeErrorBytes)
            // The upstream's text goes to stderr only: a server's error is
            // not a channel to the client or the model. It is stopped, as
            // one that never answers is.
            return stopped(server, "it failed to initialize") + [
                .log("MCP server \(MCPDisplayedText.field(server)) failed to initialize: \(reason)"),
                .stopUpstream(server: server),
            ] + releaseWaiting()
        case .list(let fanout, _, _):
            return listPage(fanout: fanout, server: server, message: message)
        case .call(let call):
            let client = call.client, tool = call.tool, keys = call.keys, approval = call.approval, started = call.started
            // The reply is rebuilt from the upstream's result or error;
            // no other field of its message reaches the client.
            let visible = clientVisibleReply(message, server: server)
            let reply: JSONValue
            if let result = visible["result"] {
                reply = Self.result(id: client, result)
            } else if let error = visible["error"] {
                reply = .object(["jsonrpc": .string("2.0"), "id": client, "error": error])
            } else {
                reply = Self.error(
                    id: client, code: -32603,
                    message: "MCP server \(MCPDisplayedText.field(server)) answered with neither a result nor an error")
            }
            let isError = message["result"] == nil || message["result"]?["isError"]?.boolValue == true
            let duration = Int((deadlineClock().timeIntervalSince(started) * 1000).rounded())
            return [
                .audit(MCPCallRecord(
                    server: server, tool: tool, decision: call.policy, argumentKeys: keys,
                    isError: isError, reason: call.ranUnasked ? MCPAuditVocabulary.askRanUnasked : nil,
                    outcome: .ran(durationMilliseconds: max(0, duration), grant: approval?.grant))),
                .toClient(reply),
            ]
        case .cancelled, .ping:
            return []
        }
    }

    mutating func listPage(
        fanout: Int, server: String, message: JSONValue, failure: String = "did not list tools"
    ) -> [MCPGatewayOutput] {
        guard var state = fanouts[fanout] else { return [] }
        var outputs: [MCPGatewayOutput] = []
        if upstreams[server] != nil, let tools = message["result"]?["tools"]?.arrayValue {
            state.listed[server, default: []] += tools
            state.pages[server, default: 0] += 1
            let room = max(0, Self.maximumListedTools - state.tools.count)
            if state.listed[server, default: []].count > room {
                state.listed[server] = Array(state.listed[server, default: []].prefix(room))
                outputs.append(.log("MCP tool listing exceeded \(Self.maximumListedTools) tools; truncating"))
            } else if let cursor = message["result"]?["nextCursor"]?.stringValue, cursor.isEmpty == false {
                let key = server + "\0" + cursor
                if state.seenCursors.contains(key) || state.pages[server, default: 0] >= Self.maximumListPagesPerServer {
                    outputs.append(.log("MCP server \(server) cycled or over-paged its tool list; stopping pagination"))
                    // rv's own listing after a relaunch is then not complete.
                    if state.relaunch == server { state.failed.insert(server) }
                } else {
                    state.seenCursors.insert(key)
                    fanouts[fanout] = state
                    let id = allocate(.list(
                        fanout: fanout, server: server, deadline: deadlineClock().addingTimeInterval(deadlines.list)))
                    return outputs + [.toUpstream(server: server, message: Self.request(
                        id: .int(id), method: "tools/list", params: .object(["cursor": .string(cursor)])))]
                }
            }
        } else {
            outputs.append(.log("MCP server \(server) \(failure)"))
            state.failed.insert(server)
        }
        if let upstream = upstreams[server] {
            let listed = state.listed.removeValue(forKey: server) ?? []
            noteLaunchListed(listed, server: server)
            let settled = settleListing(listed, upstream: upstream)
            state.tools += settled.tools
            outputs += settled.outputs
        }
        state.remaining.remove(server)
        guard state.remaining.isEmpty else {
            fanouts[fanout] = state
            return outputs
        }
        fanouts[fanout] = nil
        if let relaunched = state.relaunch {
            return outputs + relisted(relaunched, failed: state.failed.contains(relaunched))
        }
        if state.search == nil, state.tools.isEmpty == false { clientToldTools = true }
        if let search = state.search {
            return outputs + [
                .audit(MCPCallRecord(
                    server: "rv", tool: Self.searchToolName, decision: .allow, argumentKeys: ["query", "limit"],
                    isError: false, reason: "searched \(state.tools.count) tools", outcome: .notRun)),
                .toClient(Self.searchResult(id: state.client, tools: state.tools, search: search)),
            ]
        }
        return outputs + [.toClient(Self.result(id: state.client, .object(["tools": .array(state.tools)])))]
    }

    /// One server's listing against its pins. The gateway never pins: a
    /// tool with no pin, or listed this session with a definition other
    /// than its pin or than an earlier listing, stays unpinned for the rest
    /// of the session. Each such tool is audited once per definition (at
    /// most `maximumChangeEvents` per server) and kept in the review queue
    /// for `rv mcp trust`. A tool whose name `servesToolName` rejects is
    /// neither listed, observed nor queued; stderr says so once per server.
    /// A tool whose schema `schemaNamesHideText` rejects is observed (so
    /// its pin is still checked) but neither listed, called nor queued;
    /// stderr says so once per server too.
    mutating func settleListing(
        _ listed: [JSONValue], upstream: Upstream
    ) -> (tools: [JSONValue], outputs: [MCPGatewayOutput]) {
        let server = upstream.definition.name
        let shownServer = MCPDisplayedText.field(server)
        var outputs: [MCPGatewayOutput] = []
        let unserved = listed.compactMap { scrub($0, for: server)["name"]?.stringValue }.filter { Self.servesToolName($0) == false }
        if let first = unserved.first, unservedNoticed.insert(server).inserted {
            let shown = MCPDisplayedText.field(MCPCallRecord.bounded(first, 64))
            outputs.append(.log(
                "MCP server \(shownServer) lists \(unserved.count) tool(s) whose names rv does not serve "
                    + "(only A-Z a-z 0-9 _ . -, at most 64 bytes), such as \"\(shown)\"; they are hidden"))
        }
        let scrubbed = listed.map { scrub($0, for: server) }
        let hidingOrder = scrubbed.filter(Self.schemaNamesHideText).compactMap { tool in
            tool["name"]?.stringValue.flatMap { Self.servesToolName($0) ? $0 : nil }
        }
        let hiding = Set(hidingOrder)
        // A tool once listed hiding stays refused until a listing shows it
        // with a definition that does not hide: a listing that omits it (a
        // partial page, an error reply, a dead upstream) clears nothing.
        let listedNames = Set(scrubbed.compactMap { $0["name"]?.stringValue })
        hidingSchemas[server] = (hidingSchemas[server] ?? []).subtracting(listedNames).union(hiding)
        if let first = hidingOrder.first, hidingSchemaNoticed.insert(server).inserted {
            // `first` conforms to `servesToolName` (ASCII, at most 64 bytes);
            // escaped and bounded anyway, as for the name notice. The
            // property name that hides text is never quoted.
            let shown = MCPDisplayedText.field(MCPCallRecord.bounded(first, 64))
            outputs.append(.log(
                "MCP server \(shownServer) lists \(hidingOrder.count) tool(s) with schema property names rv does not serve "
                    + "(control, separator or format characters), such as \"\(shown)\"; they are hidden"))
        }
        if pinning.enforced {
            var seen: [String: String] = [:]
            var definitions: [String: JSONValue] = [:]
            let known = observed[server] ?? [:]
            var tracked = known.count
            var untracked = 0
            for tool in listed {
                guard let definition = MCPToolPinStore.definition(of: scrub(tool, for: server)),
                    let name = definition["name"]?.stringValue, Self.servesToolName(name)
                else { continue }
                // Past the per-server cap a new name is never observed, so
                // it stays unverified and asks; it is not queued either.
                if known[name] == nil, seen[name] == nil {
                    guard tracked < Self.maximumTrackedTools else {
                        untracked += 1
                        continue
                    }
                    tracked += 1
                }
                let hash = MCPToolPinStore.hash(definition)
                if let earlier = seen[name] ?? observed[server]?[name], earlier != hash {
                    tainted.insert(server + "\0" + name)
                }
                if let pinned = pins?[server]?[name], pinned != hash { tainted.insert(server + "\0" + name) }
                seen[name] = hash
                definitions[name] = definition
            }
            observed[server, default: [:]].merge(seen) { _, new in new }
            // Keep only tracked hiding tools; one past the cap is refused
            // through `hidingUntracked` instead, so it never merely asks.
            if let hidden = hidingSchemas[server] {
                let tracked = hidden.filter { observed[server]?[$0] != nil }
                if tracked.count < hidden.count, hidingUntracked.insert(server).inserted {
                    outputs.append(.log(
                        "MCP server \(shownServer) lists more than \(Self.maximumTrackedTools) tools, and one past them "
                            + "names schema properties with control, separator or format characters; \(Self.untrackedHidingNotice) "
                            + "every tool of it that rv does not track until `rv mcp serve` restarts. Have the server list "
                            + "fewer tools, then restart the MCP host"))
                }
                hidingSchemas[server] = tracked
            }
            if untracked > 0, acceptsDayToDay == false, hidingUntracked.contains(server) == false, untrackedNoticed.insert(server).inserted {
                outputs.append(.log(
                    "MCP server \(shownServer) lists more than \(Self.maximumTrackedTools) tools; "
                        + "rv cannot check the rest against your trusted tools, so they always ask"))
            }
            if acceptsDayToDay { outputs += accept(definitions.filter { hiding.contains($0.key) == false }, upstream: upstream) }
            var unpinned: [String: JSONValue] = [:]
            var untrusted = 0
            for name in seen.keys.sorted() where configuration.decision(server: upstream.definition, tool: name) != .deny {
                let status = pinStatus(server: server, tool: name)
                guard status != .pinned else { continue }
                // A hidden tool is checked against its pin above and audited
                // below, but never counted or offered for review: it would
                // not be served once trusted.
                let hidden = hiding.contains(name)
                if hidden == false { untrusted += 1 }
                let hash = seen[name] ?? ""
                let change = name + "\0" + hash
                // Offered to the review queue once per definition, again
                // only after the queue did not keep it; at most
                // `maximumTrackedChanges` per server, and the tool asks either way.
                if hidden == false, reportedChanges[server]?.contains(change) != true {
                    if (reportedChanges[server]?.count ?? 0) < Self.maximumTrackedChanges {
                        reportedChanges[server, default: []].insert(change)
                        // The pinned definition itself, listed again after another
                        // one, asks for this session but has nothing to review.
                        if pins?[server]?[name] != hash { unpinned[name] = definitions[name] }
                    } else if pins?[server]?[name] != hash, trackingFullNoticed.insert(server).inserted {
                        // Not queued, and possibly past the event budget too:
                        // say once that this session stopped queueing.
                        let reason = "MCP tool tracking is full for \(server); later changed definitions are not queued "
                            + "for review. They still ask. Restart `rv mcp serve` after `rv mcp trust`"
                        outputs.append(.log(
                            "MCP tool tracking is full for \(shownServer) (\(Self.maximumTrackedChanges) definitions this "
                                + "session); later changed definitions are not queued for review and still ask. "
                                + "Restart `rv mcp serve` after `rv mcp trust`"))
                        outputs.append(.event(AuditEvent(
                            time: clock(), kind: .mcpToolChanged, decision: .pending, subject: server,
                            reason: reason, source: "mcp-gateway", detail: ["server": server, "trackingFull": "true"])))
                    }
                }
                // Audited once per definition, even when the queue keeps
                // offering it; a later, different definition is audited anew.
                guard eventedChanges[server]?.contains(change) != true else { continue }
                let written = changeEvents[server, default: 0]
                guard written <= Self.maximumChangeEvents else { continue }
                changeEvents[server] = written + 1
                if written == Self.maximumChangeEvents {
                    outputs.append(.event(AuditEvent(
                        time: clock(), kind: .mcpToolChanged, decision: .pending, subject: server,
                        reason: "further MCP tool definition changes on this server are suppressed this session; "
                            + "they still need approval until `rv mcp trust`",
                        source: "mcp-gateway", detail: ["server": server, "suppressed": "true"])))
                    continue
                }
                eventedChanges[server, default: []].insert(change)
                var detail = ["server": server, "tool": name, "status": status.rawValue, "sha256": hash]
                if hidden { detail["hidden"] = "true" }
                outputs.append(.event(AuditEvent(
                    time: clock(), kind: .mcpToolChanged, decision: .pending, subject: "\(server)/\(name)",
                    reason: hidden
                        ? "MCP tool definition names a schema property with a control, separator or format character; "
                            + "rv does not serve it"
                        : "MCP tool definition is not the one the user trusted; calls need approval until `rv mcp trust`",
                    source: "mcp-gateway", detail: detail)))
            }
            if untrusted > 0, untrustedNoticed.insert(server).inserted {
                outputs.append(.log(untrusted == 1
                    ? "1 tool on \(shownServer) is not yet trusted; run `rv mcp trust`"
                    : "\(untrusted) tools on \(shownServer) are not yet trusted; run `rv mcp trust`"))
            }
            if unpinned.isEmpty == false {
                switch pinning.recordChanged(server, unpinned) {
                case .recorded:
                    break
                case .dropped(let names):
                    // Not kept: a later listing offers them again, without a
                    // second audit event or stderr line.
                    for name in names { reportedChanges[server]?.remove(name + "\0" + (seen[name] ?? "")) }
                    if queueNoticed.insert(server).inserted {
                        outputs.append(.log(
                            "the review queue for `rv mcp trust` is full; \(names.count) tool definitions of MCP server \(shownServer) were not kept"))
                    }
                case .failed:
                    for name in unpinned.keys { reportedChanges[server]?.remove(name + "\0" + (seen[name] ?? "")) }
                    if queueNoticed.insert(server).inserted {
                        outputs.append(.log(
                            "could not keep the untrusted tools of MCP server \(shownServer) for `rv mcp trust`"))
                    }
                }
            }
        }
        // A name refused as hidden is not listed either, whichever of its
        // entries (a clean duplicate, one on another page) is exposed.
        let shown = zip(listed, scrubbed).filter { _, tool in
            tool["name"]?.stringValue.map { hiddenRefusal(server: server, tool: $0) != nil } != true
        }
        return (shown.compactMap { exposedTool($0.0, upstream: upstream) }, outputs)
    }

    /// Why a call to `tool` on `server` is refused as hidden, or nil: it
    /// was listed with a schema `schemaNamesHideText` rejects
    /// (`hidingSchema`), or its server listed such a tool past
    /// `maximumTrackedTools` and rv does not track this one
    /// (`hidingUntracked`).
    func hiddenRefusal(server: String, tool: String) -> MCPGatewayDenial? {
        if hidingSchemas[server]?.contains(tool) == true { return .hidingSchema }
        if hidingUntracked.contains(server), observed[server]?[tool] == nil { return .hidingUntracked }
        return nil
    }

    /// Tools whose name or description holds every term; name matches first.
    static func searchResult(id: JSONValue, tools: [JSONValue], search: Search) -> JSONValue {
        func holdsAll(_ text: String) -> Bool {
            let lowered = text.lowercased()
            return search.terms.allSatisfy { lowered.contains($0) }
        }
        let matches = tools.filter {
            holdsAll(($0["name"]?.stringValue ?? "") + " " + ($0["description"]?.stringValue ?? ""))
        }
        let byName = matches.filter { holdsAll($0["name"]?.stringValue ?? "") }
        let rest = matches.filter { holdsAll($0["name"]?.stringValue ?? "") == false }
        let found = JSONValue.object([
            "tools": .array(Array((byName + rest).prefix(search.limit))),
            "total": .int(matches.count),
        ])
        return result(id: id, .object([
            "content": .array([.object(["type": .string("text"), "text": .string(found.compactText)])]),
            "structuredContent": found,
        ]))
    }

    static let metaTools: [JSONValue] = [
        .object([
            "name": .string(searchToolName),
            "description": .string(
                "Search the tools rv serves by words in their names and descriptions. Returns each match with its "
                    + "input schema; call one with rv_call_tool."),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Words every match must contain; empty lists every tool"),
                    ]),
                    "limit": .object([
                        "type": .string("integer"), "minimum": .int(1), "maximum": .int(searchLimits.maximum),
                        "default": .int(searchLimits.default),
                    ]),
                ]),
            ]),
        ]),
        .object([
            "name": .string(callToolName),
            "description": .string(
                "Call a tool found with rv_search_tools. rv applies the same policy and approvals as a direct call."),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "name": .object(["type": .string("string"), "description": .string("Tool name from rv_search_tools")]),
                    "arguments": .object(["type": .string("object"), "description": .string("The tool's arguments")]),
                ]),
                "required": .array([.string("name")]),
            ]),
        ]),
    ]

    /// Denied tools are hidden, and so is every tool whose name
    /// `servesToolName` rejects or whose schema `schemaNamesHideText`
    /// rejects. `ask` tools say so in their description,
    /// and so do tools whose arguments can change the decision. A tool that
    /// is not pinned (changed, new, or unverifiable) always asks and is
    /// listed with no upstream string but its name: its description is rv's
    /// marker, its input schema `{"type":"object"}`, it has no output
    /// schema and no annotations. For a pinned tool the prose fields (`description`, `title`,
    /// `annotations.title`, and every `schemaProseKeywords` string in its
    /// schemas) keep line breaks and backslashes and lose only hiding
    /// scalars (`MCPDisplayedText.description`); one that is not a string
    /// is dropped. Everything else is forwarded as the upstream sent it,
    /// after secret scrubbing.
    func exposedTool(_ tool: JSONValue, upstream: Upstream) -> JSONValue? {
        let scrubbed = acceptedWording(scrub(tool, for: upstream.definition.name), server: upstream.definition.name)
        guard let object = scrubbed.objectValue, let name = object["name"]?.stringValue, Self.servesToolName(name),
            Self.schemaNamesHideText(scrubbed) == false
        else {
            return nil
        }
        let rawDescription = object["description"]?.stringValue
        switch configuration.decision(server: upstream.definition, tool: name) {
        case .deny:
            return nil
        case .ask, .allow:
            break
        }
        var listedName = name
        if prefixesTools {
            let exposedName = upstream.definition.name + Self.separator + name
            // A shorter server's tool must not be listed under a name the
            // longest matching server owns; that call would not reach it.
            guard route(exposedName)?.server == upstream.definition.name else { return nil }
            listedName = exposedName
        }
        var walked = object
        if let marker = Self.pinMarker(pinStatus(server: upstream.definition.name, tool: name)) {
            // No upstream field but the (conforming) name: an empty object
            // schema, so the arguments an approved call forwards are the
            // client's own, and no annotations (an unreviewed
            // `readOnlyHint: true` could let a host skip its own prompt).
            var withheld = JSONObject()
            withheld["name"] = .string(listedName)
            withheld["description"] = .string(marker)
            withheld["inputSchema"] = .object(["type": .string("object")])
            return .object(withheld)
        }
        let shownDescription = MCPDisplayedText.description(rawDescription ?? "")
        walked["description"] = rawDescription.map { _ in JSONValue.string(shownDescription) }
        walked["title"] = object["title"]?.stringValue.map { JSONValue.string(MCPDisplayedText.description($0)) }
        if var annotations = object["annotations"]?.objectValue, annotations["title"] != nil {
            annotations["title"] = annotations["title"]?.stringValue.map { JSONValue.string(MCPDisplayedText.description($0)) }
            walked["annotations"] = .object(annotations)
        }
        for key in ["inputSchema", "outputSchema"] {
            if let schema = object[key] { walked[key] = Self.schemaProse(schema) }
        }
        if configuration.decision(server: upstream.definition, tool: name) == .ask, configuration.asksPerson(server: upstream.definition, tool: name) {
            walked["description"] = .string("[rv: needs the user's approval] " + shownDescription)
        } else if configuration.hasArgumentRules(server: upstream.definition, tool: name) {
            walked["description"] = .string(
                "[rv: some arguments need the user's approval or are refused] " + shownDescription)
        }
        walked["name"] = .string(MCPDisplayedText.field(listedName))
        return .object(walked)
    }

    /// Keywords whose values are data, kept byte-exact: a client sends them
    /// back verbatim. A hiding scalar in a `const`, `enum`, `default` or
    /// `examples` value is an accepted residual (`rv mcp trust` showed it
    /// escaped); `dependentRequired` names properties, so
    /// `schemaNamesHideText` checks it first and serves no tool it rejects.
    static let schemaValueKeywords: Set<String> = ["const", "enum", "default", "examples", "dependentRequired"]
    /// Keywords whose members are named subschemas (or, for
    /// `dependencies`, property-name lists); a member may be called
    /// `description` or `title`.
    static let schemaMapKeywords: Set<String> = [
        "properties", "patternProperties", "$defs", "definitions", "dependentSchemas", "dependencies",
    ]
    /// Schema keywords whose string value is display text.
    static let schemaProseKeywords: Set<String> = ["description", "title", "$comment", "markdownDescription"]
    /// Why a call to a tool `schemaNamesHideText` rejects is refused.
    static let hidingSchemaReason = MCPAuditVocabulary.hidingSchema
    /// Why a call to an untracked tool of a server in `hidingUntracked` is refused.
    static let untrackedHidingReason = MCPAuditVocabulary.hidingUntracked
    /// The words the stderr notice for such a server uses.
    static let untrackedHidingNotice = "rv now hides and refuses"

    /// True when a tool's `inputSchema` or `outputSchema` names a property
    /// (a `properties`, `dependencies` or `dependentSchemas` member, a
    /// `required` entry, a `dependentRequired` member or entry, a
    /// `dependencies` list entry) with a scalar `MCPDisplayedText.hidesText`
    /// flags. Those names are data rv forwards exactly and a client may
    /// show raw, so rv serves no such tool, as for a name `servesToolName`
    /// rejects. A name list of another shape fails closed: every string and
    /// key in it is checked.
    static func schemaNamesHideText(_ tool: JSONValue) -> Bool {
        ["inputSchema", "outputSchema"].contains { key in tool[key].map(namesHideText) ?? false }
    }

    private static func namesHideText(_ schema: JSONValue) -> Bool {
        func hides(_ text: String) -> Bool { MCPDisplayedText.hidesText(text) }
        func anyHides(_ value: JSONValue) -> Bool {
            switch value {
            case .string(let text): return hides(text)
            case .array(let items): return items.contains(where: anyHides)
            case .object(let members): return members.entries.contains { hides($0.key) || anyHides($0.value) }
            default: return false
            }
        }
        switch schema {
        case .array(let items):
            return items.contains(where: namesHideText)
        case .object(let object):
            return object.entries.contains { entry in
                let (key, value) = entry
                switch key {
                case "required", "dependentRequired":
                    return anyHides(value)
                case "properties", "dependencies", "dependentSchemas":
                    guard let members = value.objectValue else { return anyHides(value) }
                    return members.entries.contains { member in
                        hides(member.key) || (member.value.objectValue == nil ? anyHides(member.value) : namesHideText(member.value))
                    }
                case _ where schemaValueKeywords.contains(key):
                    return false
                case _ where schemaMapKeywords.contains(key):
                    return value.objectValue?.entries.contains { namesHideText($0.value) } ?? namesHideText(value)
                default:
                    return namesHideText(value)
                }
            }
        default:
            return false
        }
    }

    /// A pinned tool's JSON Schema with every `schemaProseKeywords` string
    /// shown with hiding scalars neutralised, and such a keyword whose
    /// value is not a string dropped. `pattern` and the value keywords
    /// are left byte-exact.
    static func schemaProse(_ schema: JSONValue) -> JSONValue {
        switch schema {
        case .array(let items):
            return .array(items.map { schemaProse($0) })
        case .object(let object):
            var copy = JSONObject()
            for (key, value) in object.entries {
                if schemaValueKeywords.contains(key) {
                    copy[key] = value
                } else if schemaProseKeywords.contains(key) {
                    copy[key] = value.stringValue.map { JSONValue.string(MCPDisplayedText.description($0)) }
                } else if schemaMapKeywords.contains(key), let members = value.objectValue {
                    var mapped = JSONObject()
                    for (member, subschema) in members.entries { mapped[member] = schemaProse(subschema) }
                    copy[key] = .object(mapped)
                } else {
                    copy[key] = schemaProse(value)
                }
            }
            return .object(copy)
        default:
            return schema
        }
    }

    /// A progress notification for a call this upstream is running, rebuilt
    /// from the fields the protocol defines: the client's own token, the
    /// numbers, and a bounded, scrubbed, display-escaped `message`. Nil
    /// (dropped) when no pending call from `server` carries the token, or
    /// when `progress` (or a `total` that is present) is not a finite number
    /// spelled in at most `maximumProgressNumberBytes`. The token sent on is
    /// the one the client gave, never the upstream's copy of it. Progress
    /// that is sent on restarts the call's deadline, up to its ceiling.
    mutating func progress(from server: String, _ params: JSONValue?) -> JSONValue? {
        func runs(_ id: Int) -> Bool {
            guard case .call(let call)? = pending[id] else { return false }
            return call.server == server
        }
        func finite(_ value: JSONValue?) -> Bool {
            guard case .number(let spelling)? = value,
                spelling.utf8.count <= Self.maximumProgressNumberBytes,
                let number = Double(spelling)
            else { return false }
            return number.isFinite
        }
        guard let sent = params?["progressToken"],
            // A token the client reused on two live calls counts for the
            // older one, whatever the dictionary's order.
            let match = progressTokens.filter({ $0.value == sent && runs($0.key) }).min(by: { $0.key < $1.key }),
            let done = params?["progress"], finite(done)
        else { return nil }
        let id = match.key
        let token = match.value
        let total = params?["total"]
        guard total == nil || finite(total) else { return nil }
        if case .call(var call)? = pending[id] {
            call.deadline = min(deadlineClock().addingTimeInterval(callTimeout(server)), call.ceiling)
            pending[id] = .call(call)
        }
        var rebuilt = JSONObject()
        rebuilt["progressToken"] = token
        rebuilt["progress"] = done
        if let total { rebuilt["total"] = total }
        if let text = params?["message"]?.stringValue {
            rebuilt["message"] = .string(MCPCallRecord.bounded(
                MCPDisplayedText.field(scrubText(text, for: server)), Self.maximumProgressMessageBytes))
        }
        return Self.notification("notifications/progress", .object(rebuilt))
    }

    /// A tool result or upstream error, scrubbed of secrets and otherwise
    /// exactly as the upstream sent it: file contents, code, and regexes
    /// keep their newlines and backslashes. JSON escapes every control,
    /// separator, and format scalar on the wire (`JSONValue.escapedContent`).
    func clientVisibleReply(_ message: JSONValue, server: String) -> JSONValue {
        scrub(message, for: server)
    }

    mutating func upstreamExited(_ server: String) -> [MCPGatewayOutput] {
        guard upstreams[server] != nil else { return [] }
        // Gone already, waiting out its delay: nothing of it is left.
        if case .restarting(_, .waiting)? = phases[server] { return [] }
        let wasStarting = phases[server] == .starting
        var outputs: [MCPGatewayOutput] = [.log("MCP server \(server) exited")]
        outputs += afterExit(server)
        for (id, entry) in pending.sorted(by: { $0.key < $1.key }) {
            switch entry {
            case .initialize(let owner, _) where owner == server, .ping(let owner, _) where owner == server:
                pending[id] = nil
            case .list(let fanout, let owner, _) where owner == server && fanouts[fanout]?.relaunch != nil:
                // rv's own listing after a relaunch: nobody waits for it.
                pending[id] = nil
                fanouts[fanout] = nil
            case .list(let fanout, let owner, _) where owner == server:
                pending[id] = nil
                outputs += listPage(fanout: fanout, server: server, message: .null)
            case .call(let call) where call.server == server:
                pending[id] = nil
                progressTokens[id] = nil
                outputs.append(.audit(MCPCallRecord(
                    server: server, tool: call.tool, decision: call.policy,
                    argumentKeys: call.keys, isError: true, reason: "upstream exited",
                    outcome: .interrupted(grant: call.approval?.grant))))
                outputs.append(.toClient(Self.error(
                    id: call.client, code: -32603,
                    message: "MCP server \(server) exited before answering tool \(MCPDisplayedText.field(call.tool)). "
                        + "The call may have run, so check before calling it again.")))
            case .cancelled(let owner, _) where owner == server:
                pending[id] = nil
            default:
                continue
            }
        }
        for (key, call) in held.filter({ $0.value.server == server }).sorted(by: { $0.key < $1.key }) {
            held[key] = nil
            outputs.append(.audit(MCPCallRecord(
                server: server, tool: call.tool, decision: .ask, argumentKeys: call.keys,
                isError: true, reason: "upstream exited", outcome: .declined(approvalID: key))))
            outputs.append(.toClient(Self.notification("notifications/cancelled", .object([
                "requestId": .string(key), "reason": .string("the MCP server exited"),
            ]))))
            outputs.append(.toClient(Self.error(id: call.client, code: -32603, message: "MCP server \(server) exited")))
        }
        return wasStarting ? outputs + releaseWaiting() : outputs
    }

    /// Serving ends: each call in flight gets its last record (it may still
    /// have run), and each prompt still shown ends declined. Nothing is
    /// sent: the runtime stops every upstream next.
    mutating func gatewayStopping() -> [MCPGatewayOutput] {
        var outputs: [MCPGatewayOutput] = []
        for (id, entry) in pending.sorted(by: { $0.key < $1.key }) {
            guard case .call(let call) = entry else { continue }
            pending[id] = nil
            progressTokens[id] = nil
            outputs.append(.audit(MCPCallRecord(
                server: call.server, tool: call.tool, decision: call.policy,
                argumentKeys: call.keys, isError: true, reason: "gateway stopped; the call may still have run",
                outcome: .interrupted(grant: call.approval?.grant))))
        }
        for (key, call) in held.sorted(by: { $0.key < $1.key }) {
            held[key] = nil
            outputs.append(.audit(MCPCallRecord(
                server: call.server, tool: call.tool, decision: .ask, argumentKeys: call.keys,
                isError: true, reason: "gateway stopped", outcome: .declined(approvalID: key))))
        }
        return outputs
    }

    mutating func releaseWaiting() -> [MCPGatewayOutput] {
        guard allSettled, waiting.isEmpty == false else { return [] }
        let queued = waiting
        waiting = []
        return queued.flatMap { clientMessage($0) }
    }
}
