import RVDomain

/// Claude Code shows `systemMessage` to the person and gives
/// `permissionDecisionReason` to the agent: a rule's stop speaks to each
/// in its own voice (`StopCard`).
func claudeRichDenyJSON(
    personText: String,
    agentText: String,
    match: RuleMatch
) -> String {
    let hookSpecificOutput =
        "{\"hookEventName\":\"PreToolUse\","
        + "\"permissionDecision\":\"deny\","
        + "\"permissionDecisionReason\":\(jsonQuoted(agentText)),"
        + "\"ruleId\":\(jsonQuoted(match.ruleID.rawValue)),"
        + "\"packId\":\(jsonQuoted(match.packID.rawValue)),"
        + "\"severity\":\(jsonQuoted(match.severity.rawValue))}"
    return "{\"systemMessage\":\(jsonQuoted(personText)),"
        + "\"hookSpecificOutput\":\(hookSpecificOutput)}\n"
}

func claudeIndeterminateDenyJSON(personText: String, agentText: String) -> String {
    let hookSpecificOutput =
        "{\"hookEventName\":\"PreToolUse\","
        + "\"permissionDecision\":\"deny\","
        + "\"permissionDecisionReason\":\(jsonQuoted(agentText))}"
    return "{\"systemMessage\":\(jsonQuoted(personText)),"
        + "\"hookSpecificOutput\":\(hookSpecificOutput)}\n"
}
