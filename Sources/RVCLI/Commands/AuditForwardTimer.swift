import Foundation
import RVFileStore

/// The Linux half of `rv audit forward --install`: a systemd user timer that
/// runs one forward pass every five minutes. Where no systemd user manager
/// answers (a container, WSL without systemd, OpenRC), rv prints the crontab
/// line instead (`cronLine`).
extension AuditForwardInstall {
    static let serviceUnit = "dev.rv.audit-forward.service"
    static let timerUnit = "dev.rv.audit-forward.timer"

    enum Timer: Equatable {
        /// Written and started. Without `lingers`, systemd stops the
        /// person's timers when they log out.
        case installed(lingers: Bool)
        /// Nothing was written: no systemd user manager answers here.
        case noUserManager
    }

    /// The oneshot service and its timer. Nil when an argument holds a line
    /// break, which a unit line cannot carry.
    static func units(_ plan: Plan) -> [(name: String, body: String)]? {
        let words = plan.programArguments.compactMap { try? SystemdUserTemplate.execStartQuoted($0) }
        guard words.count == plan.programArguments.count else { return nil }
        let service = """
            [Unit]
            Description=rv audit forward: sends new audit events

            [Service]
            Type=oneshot
            ExecStart=\(words.joined(separator: " "))

            """
        let timer = """
            [Unit]
            Description=rv audit forward: runs every \(interval / 60) minutes

            [Timer]
            OnActiveSec=1s
            OnUnitActiveSec=\(interval)s
            AccuracySec=15s
            Unit=\(serviceUnit)

            [Install]
            WantedBy=timers.target

            """
        return [(serviceUnit, service), (timerUnit, timer)]
    }

    static func unitURL(_ unit: String, home: URL) -> URL {
        home.appendingPathComponent(".config/systemd/user/\(unit)")
    }

    /// Writes both units and has the user manager start the timer.
    static func installTimer(
        _ plan: Plan, systemctl: some SystemctlApplying, lingers: (String) -> Bool = AuditForwardInstall.lingers
    ) -> Result<Timer, CommandFailure> {
        if let failure = refusedDestination(plan.forwardArguments) { return .failure(failure) }
        if let header = plaintextHeader(plan.forwardArguments) {
            return .failure(CommandFailure("header \(header) must use ${secret:NAME} in a scheduled command"))
        }
        guard systemctl.userManagerReachable() else { return .success(.noUserManager) }
        guard let units = units(plan) else {
            return .failure(CommandFailure("a systemd unit cannot hold a line break, and this command has one"))
        }
        for unit in units {
            let url = unitURL(unit.name, home: plan.home)
            guard OwnerOnlyFile.write(Data(unit.body.utf8), to: url) else {
                return .failure(CommandFailure("could not write \(url.path)"))
            }
        }
        do {
            try systemctl.enableNow(unit: timerUnit)
        } catch {
            return .failure(CommandFailure(
                "wrote \(unitURL(timerUnit, home: plan.home).path) but systemd could not start it; "
                    + "run systemctl --user enable --now \(timerUnit)"))
        }
        return .success(.installed(lingers: lingers(plan.userName)))
    }

    /// `loginctl enable-linger` keeps a person's units running after they
    /// log out; logind marks it with a file named after the account.
    static func lingers(_ userName: String) -> Bool {
        FileManager.default.fileExists(atPath: "/var/lib/systemd/linger/\(userName)")
    }

    /// What `rv audit forward --install` prints once the timer runs.
    static func timerText(_ plan: Plan, lingers: Bool) -> String {
        let timer = unitURL(timerUnit, home: plan.home).path
        let service = unitURL(serviceUnit, home: plan.home).path
        return """
            wrote \(timer)
            it runs `rv audit forward` every \(interval / 60) minutes, from now on
            see when it runs next, and what it said:
              systemctl --user list-timers \(timerUnit)
              journalctl --user -u \(serviceUnit)
            remove it:
              \(removeCommand(timer: timer, service: service))

            """ + (lingers ? "" : """

            It stops when \(plan.userName) logs out. To keep forwarding then too:
              \(lingerCommand)

            """)
    }

    static let lingerCommand = "loginctl enable-linger"

    static func removeCommand(timer: String, service: String) -> String {
        "systemctl --user disable --now \(timerUnit); rm \(shellQuote(timer)) \(shellQuote(service))"
    }

    /// Where an installed timer sends, when that is not `ingest`; nil when
    /// there is no timer. `unit` is the service unit's text.
    static func timerConflict(unit: Data?, ingest: URL) -> String? {
        guard let unit else { return nil }
        let commands = String(decoding: unit, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("ExecStart=") }
        guard commands.count == 1, let line = commands.first,
            let arguments = SystemdUserTemplate.execStartWords(line.dropFirst("ExecStart=".count))
        else { return "an unreadable systemd unit" }
        return conflict(arguments: arguments, ingest: ingest)
    }

    /// Where a scheduled command sends, when that is not `ingest`.
    static func conflict(arguments: [String], ingest: URL) -> String? {
        guard let target = values(forFlag: "--to", in: arguments).last else {
            return "the organization policy's audit.forward"
        }
        return target == ingest.absoluteString ? nil : target
    }
}

extension SetupRun {
    /// `rv uninstall`: stop the forward's timer, and a pass that is running,
    /// before their files go. Best effort.
    static func stopAuditForwardTimer(env: SetupEnvironment, layout: OwnedPaths, files: FileOps) {
        guard env.supervisor == .systemdUser, env.touchSystemd,
            layout.auditForwardUnits.contains(where: { files.fileExists($0) })
        else { return }
        for unit in [AuditForwardInstall.timerUnit, AuditForwardInstall.serviceUnit] {
            try? env.systemctl.disableNow(unit: unit)
        }
    }
}
