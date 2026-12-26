import RVDomain

// MARK: - Why

extension SelfProtectionGuard {
    /// What made `weakensPolicy` true, for the stop's `cause` line: always
    /// content (a path rv protects is another guard's), naming the first
    /// rv command that weakens rv, or where rv may run unseen. Read only
    /// after `weakensPolicy` said yes.
    public static func cause(_ command: ShellCommand) -> StopCause {
        let launched = launchedForSelfProtection(command)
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

// MARK: - A shell fed rv's words

extension SelfProtectionGuard {
    /// Whether `command` weakens rv through a shell that reads its program
    /// from stdin: `echo rv auth github logout | sh`, `printf 'rv auth
    /// github %s --stdin' login | sh`, a here-string or heredoc into
    /// `bash`. The words a shell runs that way are plain text rv reads in
    /// full, so the host's stop list keeps the stop (never-stop proof
    /// NEVER-01). So does an owner's command handed to a shell runner
    /// (`ssh localhost rv usage 500 a day`, GUARD-01). An interpreter
    /// reading stdin (`| python3`) is a program rv cannot read and is not
    /// counted here.
    package static func feedsShell(_ command: ShellCommand) -> Bool {
        guard weakensPolicy(command) else { return false }
        if startsShellOnStdin(command.rawValue) { return true }
        return launchedForSelfProtection(command).contains { launched in
            if runnerNamesOwnersCommand(launched) { return true }
            guard let program = launched.guardArgv.first else { return false }
            let isShell = shellNames.contains(program) || program == "source" || program == "."
            return isShell && readsProgramFromStdin(launched)
        }
    }
}
