#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore

// What rv runs in a box besides the agent, written once for every wall.

extension BoxGuestMachine {
    /// The guest command for one session, as the image's user.
    func sessionCommand(
        for request: BoxAttachRequest, name: String, workingDirectory: String, home: String? = nil
    ) -> BoxGuestCommand {
        var command = BoxGuestCommand(
            name: name,
            arguments: request.terminal
                ? MicroVMGuest.commandArguments(request.command, terminal: true)
                : [MicroVMGuest.relayPath, "--exec-group"] + request.command)
        var names: [String] = []
        var values: [String: String] = [:]
        for entry in request.environment {
            guard let equals = entry.firstIndex(of: "=") else { continue }
            let name = String(entry[..<equals])
            names.append(name)
            values[GuestEnvironment.forwardedPrefix + name] = String(entry[entry.index(after: equals)...])
        }
        let terminalEntries = request.terminalEnvironment.compactMap { entry -> (String, String)? in
            guard let equals = entry.firstIndex(of: "=") else { return nil }
            return (String(entry[..<equals]), String(entry[entry.index(after: equals)...]))
        }
        var environment = BoxClaudeLogin.applied(to: GuestEnvironment.build(
            image: imageEnvironment,
            forwarded: names.filter(GuestEnvironment.isValidName),
            host: values,
            terminal: request.terminal,
            terminalEntries: terminalEntries.isEmpty ? [("TERM", BoxTerminalEnvironment.fallbackTerm)] : terminalEntries
        ))
        if browser != nil { environment = BoxBrowser.applied(to: environment) }
        // A joining agent's own home (``BoxAgentSeat/homeDirectory``).
        if let home { environment = environment.filter { !$0.hasPrefix("HOME=") } + ["HOME=\(home)"] }
        command.environment = environment
        command.directory = workingDirectory
        command.terminal = request.terminal
        return command
    }

    /// Runs `command` to its end and returns its raw status, 1 when that
    /// was lost; nil when it did not start.
    package func finish(_ command: BoxGuestCommand) async -> Int32? {
        guard let process = try? await self.command(command) else { return nil }
        guard (try? await process.start()) != nil else {
            await process.close()
            return nil
        }
        let status = (try? await process.wait()) ?? 1
        await process.close()
        return status
    }

    /// Runs `arguments` in the guest as the image's user, output kept off
    /// the terminal. True when it exited 0.
    private func runQuietly(_ arguments: [String], name: String) async -> Bool {
        var command = BoxGuestCommand(name: name, arguments: arguments)
        let output = CapturedOutput()
        command.output = output
        command.errors = output
        return await finish(command) == 0
    }

    /// Makes a joining agent's home and its worktree on `branch`, as the
    /// image's user. False when it could not (not a git repository, for one).
    func prepareSeat(_ directory: String, branch: String, home: String) async -> Bool {
        await runQuietly(
            BoxAgentSeat.seatArguments(projectPath: project, directory: directory, branch: branch, home: home),
            name: "rv-seat")
    }

    /// Copies launch `token`'s staged box home into the guest home, as the
    /// image's user (`rv-box-init --home`). False when it did not finish.
    package func copyStagedHome(token: String, home: String?) async -> Bool {
        guard let arguments = BoxHomeStage.guestArguments(token: token, home: home ?? plan.home) else { return false }
        // Files an unflushed stop left as zeros go first, so the copy
        // writes them again. Best effort: the copy runs either way.
        if let repair = BoxHomeStage.repairArguments(token: token, home: home ?? plan.home) {
            _ = await runQuietly(repair, name: "rv-repair")
        }
        return await runQuietly(arguments, name: "rv-home")
    }

    /// Leaves the project tree as the guest sees it at
    /// `layout.homecomingArchive` for rv to bring home (plan 1.8,
    /// ``BoxProjectExport``; rv reads it as untrusted). Runs as the image's
    /// user, who owns the tree. Written whole beside it and renamed into
    /// place only when the guest's tar exited 0; false otherwise.
    func exportProject(to layout: BoxProjectVMLayout) async -> Bool {
        await exportGuest(
            BoxProjectExport.guestArguments(projectPath: project), into: layout.homecoming,
            as: layout.homecomingArchive, keepEmpty: true)
    }

    /// Leaves a joining agent's work (its worktree as a git bundle,
    /// ``BoxSeatExport``) at `layout.seatBundle(seat)` for rv to fetch home
    /// as its branch. True when it is there, or there was nothing new.
    func exportSeat(worktree: String, seat: String, to layout: BoxProjectVMLayout) async -> Bool {
        guard let bundle = layout.seatBundle(seat) else { return false }
        if mkdir(layout.homecoming, 0o700) != 0, errno != EEXIST { return false }
        return await exportGuest(
            BoxSeatExport.guestArguments(worktree: worktree, seat: seat), into: layout.seatBundles, as: bundle,
            keepEmpty: false)
    }

    /// Runs `arguments` as the image's user with stdout into a new file in
    /// `folder` (made owner-only when missing, and checked to be the
    /// user's own folder), renamed to `path` only when the guest exited 0.
    /// Empty output with `keepEmpty` false leaves nothing and is success.
    private func exportGuest(_ arguments: [String], into folder: String, as path: String, keepEmpty: Bool) async -> Bool {
        if mkdir(folder, 0o700) != 0, errno != EEXIST { return false }
        var info = stat()
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            return false
        }
        let staged = "\(folder)/.export.\(getpid()).\(UInt32.random(in: 0...UInt32.max)).new"
        let fd = open(staged, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let sink = FileSink(fd: fd)
        var command = BoxGuestCommand(name: "rv-export", arguments: arguments)
        command.output = sink
        command.errors = CapturedOutput()
        let status = await finish(command)
        let written = sink.finish()
        guard status == 0, written else {
            unlink(staged)
            return false
        }
        if !keepEmpty, lstat(staged, &info) == 0, info.st_size == 0 {
            unlink(staged)
            return true
        }
        guard rename(staged, path) == 0 else {
            unlink(staged)
            return false
        }
        return true
    }

    /// Runs `rv-box-turns <verb> <words>` in the guest as the image's user, who
    /// owns the tree and nothing of rv's, on `seat`'s record (nil: the
    /// main seat). The start checkpoint finds its seat from
    /// `workingDirectory`, the session's own. Nil when it did not start (an
    /// image from before turns has no script).
    func turn(_ call: BoxTurnCall, seat: String? = nil, workingDirectory: String = "/") async -> BoxTurnRun? {
        var command = BoxGuestCommand(name: "rv-turns", arguments: call.guestArguments(seat: seat))
        command.directory = workingDirectory
        let output = CapturedOutput()
        let errors = CapturedOutput()
        command.output = output
        command.errors = errors
        guard let status = await finish(command) else { return nil }
        return BoxTurnRun(status: status, stdout: output.text, stderr: errors.text)
    }
}

/// What one `rv-box-turns` run printed, and its status.
struct BoxTurnRun: Sendable {
    var status: Int32
    var stdout: String
    var stderr: String
}
