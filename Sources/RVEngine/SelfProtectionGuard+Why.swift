import RVDomain

// MARK: - Why

extension SelfProtectionGuard {
    /// What made `weakensPolicy` true, for the stop's `cause` line: always
    /// content (a path rv protects is another guard's), naming the first
    /// rv command that weakens rv, or where rv may run unseen. Read only
    /// after `weakensPolicy` said yes.
    public static func cause(_ command: ShellCommand) -> StopCause {
        let launched = followingFindExec(launchedCommandHeads(selfProtectionLaunchView(command.rawValue)))
        if let hit = launched.first(where: { launchWeakens($0, xargsDepth: 0) }) {
            if hit.truncated { return .content("part of it rv could not follow may run rv") }
            if hit.headIsDynamic { return .content("\(clipped(hit.head)) may be rv") }
            if let program = hit.guardArgv.first, opaqueScriptText(hit) != nil,
               program != CommandVocabulary.program {
                return .content("the \(program) script runs rv")
            }
            return .content("runs \(clipped(hit.guardArgv.prefix(6).joined(separator: " ")))")
        }
        if launched.contains(where: runsBareRVOutOfReach) { return .content("runs rv without a terminal") }
        if let reader = launched.first(where: readsProgramFromStdin), let program = reader.guardArgv.first,
           reader.headIsDynamic == false {
            return .content("the program \(clipped(program)) reads from stdin names rv")
        }
        return .content("text it feeds a shell or interpreter runs rv")
    }

    private static func clipped(_ text: String) -> String {
        let line = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        return line.count > 48 ? String(line.prefix(47)) + "…" : line
    }
}
