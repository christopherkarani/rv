#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import RVDomain
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import RVIsolationCore
import RVSecrets

/// `rv connect [<console url>]`: device-code sign-in, then forwarding.
///
/// Owner only, at a terminal: it stores a credential, writes rv's
/// forwarding schedule, and decides where this machine's audit trail goes,
/// so an agent must not run it (`SelfProtectionGuard` floors it).
struct Connect: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: CommandVocabulary.Command.connect.rawValue,
        abstract: "Link this machine to an rv Console with a code, then forward its audit trail.",
        subcommands: [ConnectLink.self, ConnectStatusCommand.self],
        defaultSubcommand: ConnectLink.self
    )
}

/// The sign-in itself: `rv connect [<console url>]` lands here as the
/// default subcommand. A positional on `Connect` would shadow `status`.
struct ConnectLink: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "link", abstract: "Link this machine to an rv Console with a code.", shouldDisplay: false)

    @Argument(help: "Console URL. Default: the console this machine is connected to, $RV_CONSOLE_URL, or \(ConnectRun.defaultConsole).")
    var console: String?
    @OptionGroup var format: FormatFlags

    func run() async throws {
        let command = CommandVocabulary.Command.connect.rawValue
        let ctx = CommandContext.current(command: command, json: false, robot: false, plain: true, noColor: true)
        guard LoosenRoute.isOwnerTerminal() else {
            try ctx.fail(OwnerGateRefusal.ttyRequired.message(command: command, subject: .allowlistEntry), exitCode: OwnerGateRefusal.ttyRequired.exitCode)
        }
        guard format.json == false, format.robot == false else {
            try ctx.fail(OwnerGateRefusal.robotRefused.message(command: command, subject: .allowlistEntry), exitCode: OwnerGateRefusal.robotRefused.exitCode)
        }
        let home = try ctx.requireHome()
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        let secrets = SecretsEnvironment.live(home: home)
        let target: ConnectRun.Console
        switch ConnectRun.Console.choose(
            typed: console, environment: CLIProcess.environment(), previous: ConsoleConnection.load(configDirectory)?.console)
        {
        case .failure(let failure): try ctx.failError(failure.message)
        case .success(let chosen): target = chosen
        }
        guard let device = ConnectRun.deviceName(hostName: ProcessInfo.processInfo.hostName) else {
            try ctx.failError("This machine's host name is not one the console accepts; set one in System Settings > General > Sharing")
        }
        let homeURL = URL(fileURLWithPath: home.rawValue, isDirectory: true)
        if let failure = ConnectFlow.precheck(console: target, home: homeURL, secrets: secrets) {
            try ctx.failError(failure.message)
        }
        let io = ConnectFlow.IO.live(animate: CLIProcess.stdoutIsTTY())
        let grant: ConnectRun.Grant
        switch ConnectFlow.authorize(console: target, deviceName: device, io: io) {
        case .failure(let failure):
            try ctx.failError(failure.message, label: "Check your network, then try again:", commands: ["rv connect"])
        case .success(let granted): grant = granted
        }
        guard let userName = AuditForwardInstall.accountName() else {
            try ctx.failError("Could not read the account name from the passwd entry")
        }
        let plan = AuditForwardInstall.Plan(
            home: homeURL, rvExecutable: MCPExecutable.currentPath(), userID: getuid(), userName: userName,
            forwardArguments: ConnectFlow.forwardArguments(target))
        let outcome = ConnectFlow.complete(
            grant: grant, console: target, plan: plan, secrets: secrets,
            steps: .live(hostName: ProcessInfo.processInfo.hostName, home: home))
        io.write(outcome.text)
        if outcome.failed { throw ExitCode(1) }
    }
}

struct ConnectStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status", abstract: "Is this machine still sending to the console: last sent, lag, errors.")

    @OptionGroup var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "connect status", format: format)
        let home = try ctx.requireHome()
        let layout = OwnedPaths(home: home)
        #if os(macOS)
        let scheduled: Bool? = FileManager.default.fileExists(atPath: layout.auditForwardLaunchAgent)
        #else
        // No timer may still mean a crontab line, which rv cannot see.
        let scheduled: Bool? = FileManager.default.fileExists(atPath: layout.auditForwardTimer) ? true : nil
        #endif
        let report = ConnectStatusReport.read(
            configDirectory: RVPolicyPaths.configDirectory(home: home), scheduled: scheduled)
        if ctx.explicitRobot {
            ctx.writeStdout(try RobotJSON.encode(report.robot) + "\n")
            return
        }
        let palette = BoxInk.palette(isTerminal: CLIProcess.stdoutIsTTY(), environment: CLIProcess.environment())
        ctx.writeStdout(BoxInk.paint(report.text(now: Date()), palette: palette))
    }
}

/// The imperative half of `rv connect`: each effect behind a seam, so the
/// whole flow runs in tests against a fake console, store and launchd.
enum ConnectFlow {
    struct IO {
        var exchange: (URLRequest) -> DirectHTTP.Exchange
        var openBrowser: (URL) -> Bool
        var sleep: (TimeInterval) -> Void
        var now: () -> Date
        var write: (String) -> Void
        /// Redraw the waiting dots in place (a terminal); otherwise one line.
        var animate: Bool

        static func live(animate: Bool) -> IO {
            IO(
                exchange: { DirectHTTP.exchange($0) },
                openBrowser: openInBrowser,
                sleep: { Thread.sleep(forTimeInterval: $0) },
                now: { Date() },
                write: { CommandContext.writeStdout($0) },
                animate: animate)
        }
    }

    /// The effects after the console handed over the token.
    struct Steps {
        /// Stores the token as `RV_CONSOLE_TOKEN`.
        var storeToken: (Data) -> Result<Void, CommandFailure>
        /// Writes `console.json`.
        var record: (ConsoleConnection) -> Bool
        /// One forward pass right now, so "events flowing" is something rv saw.
        var forwardOnce: (URL) -> Result<String, CommandFailure>
        /// Installs and starts the schedule: the LaunchAgent on macOS, a
        /// systemd user timer on Linux. Where no systemd user manager
        /// answers, the crontab line to add instead.
        var schedule: (AuditForwardInstall.Plan) -> Result<Schedule, CommandFailure>
        var now: () -> Date
    }

    enum Schedule: Equatable {
        case installed
        /// Installed, and systemd stops it when the person logs out.
        case installedUntilLogout
        case crontab(String)
    }

    static let header = "Authorization=Bearer ${secret:\(ConnectRun.tokenSecret)}"

    static func forwardArguments(_ console: ConnectRun.Console) -> [String] {
        ["--to", console.ingest.absoluteString, "--header", header]
    }

    /// Everything that would make the code pointless, checked before a
    /// person is asked to confirm it.
    static func precheck(console: ConnectRun.Console, home: URL, secrets: SecretsEnvironment) -> CommandFailure? {
        if let reason = secrets.managed.invalidReason {
            return CommandFailure("organization policy is invalid: \(reason)")
        }
        let agent = home.appendingPathComponent("Library/LaunchAgents/\(AuditForwardInstall.label).plist")
        if let other = agentConflict(plist: try? Data(contentsOf: agent), ingest: console.ingest) {
            return CommandFailure(
                "rv audit forward --install already sends this machine's audit trail to \(DisplayedText.field(other)); "
                    + "one LaunchAgent forwards to one place. Remove \(agent.path) (launchctl bootout gui/\(getuid())/\(AuditForwardInstall.label)) first")
        }
        let unit = AuditForwardInstall.unitURL(AuditForwardInstall.serviceUnit, home: home)
        if let other = AuditForwardInstall.timerConflict(unit: try? Data(contentsOf: unit), ingest: console.ingest) {
            let timer = AuditForwardInstall.unitURL(AuditForwardInstall.timerUnit, home: home)
            let remove = AuditForwardInstall.removeCommand(timer: timer.path, service: unit.path)
            return CommandFailure(
                "rv audit forward --install already sends this machine's audit trail to \(DisplayedText.field(other)); "
                    + "one timer forwards to one place. Remove it first: \(remove)")
        }
        if case .success(let configuration) = SecretsRun.configuration(secrets),
            let existing = configuration.secret(named: ConnectRun.tokenSecret),
            existing.source != .keychain(service: SecretKeychain.service, account: ConnectRun.tokenSecret)
        {
            return CommandFailure(
                "\(ConnectRun.tokenSecret) reads from \(existing.source.locator); rv connect stores its token in \(SecretKeychain.service). Rename that secret first")
        }
        return nil
    }

    /// Where an installed forward LaunchAgent sends, when that is not `ingest`.
    static func agentConflict(plist: Data?, ingest: URL) -> String? {
        guard let plist else { return nil }
        guard let object = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
            let arguments = object["ProgramArguments"] as? [String]
        else { return "an unreadable LaunchAgent" }
        return AuditForwardInstall.conflict(arguments: arguments, ingest: ingest)
    }

    /// Steps 1 and 3 of the device flow, printing the frame's first lines.
    static func authorize(console: ConnectRun.Console, deviceName: String, io: IO) -> Result<ConnectRun.Grant, CommandFailure> {
        let started: ConnectRun.DeviceGrant
        switch io.exchange(request(console.deviceEndpoint, body: ConnectRun.deviceRequestBody(deviceName: deviceName))) {
        case .failed(let message): return .failure(CommandFailure("could not reach \(console.shownHost): \(message)"))
        case .response(let status, let body):
            switch ConnectRun.deviceGrant(status: status, body: body) {
            case .failure(let failure): return .failure(failure)
            case .success(let grant): started = grant
            }
        }
        let page = console.connectPage(code: started.userCode)
        io.write(ConnectRun.Text.opening(console))
        if io.openBrowser(page) == false { io.write(ConnectRun.Text.noBrowser(page)) }
        io.write(ConnectRun.Text.code(started))
        io.write(ConnectRun.Text.waiting(tick: 0) + (io.animate ? "" : "\n"))
        let deadline = io.now().addingTimeInterval(started.expiresIn)
        var interval = started.interval
        var tick = 0
        var transportFailures = 0
        let endWaiting = { if io.animate { io.write("\n") } }
        while true {
            var waited: TimeInterval = 0
            while waited < interval {
                let step = min(1, interval - waited)
                io.sleep(step)
                waited += step
                tick += 1
                if io.animate { io.write("\r" + ConnectRun.Text.waiting(tick: tick)) }
            }
            if io.now() >= deadline {
                endWaiting()
                return .failure(CommandFailure(ConnectRun.Text.expired))
            }
            let answer: ConnectRun.PollAnswer
            switch io.exchange(request(console.tokenEndpoint, body: ConnectRun.tokenRequestBody(deviceCode: started.deviceCode))) {
            case .failed(let message):
                transportFailures += 1
                guard transportFailures < 4 else {
                    endWaiting()
                    return .failure(CommandFailure("lost \(console.shownHost): \(message)"))
                }
                continue
            case .response(let status, let body):
                transportFailures = 0
                answer = ConnectRun.pollAnswer(status: status, body: body, deviceName: deviceName)
            }
            switch answer {
            case .pending: continue
            case .slowDown(let next): interval = min(max(next ?? interval + 5, interval), 60)
            case .granted(let grant):
                endWaiting()
                io.write("\n")
                return .success(grant)
            case .refused:
                endWaiting()
                return .failure(CommandFailure(ConnectRun.Text.refused))
            case .expired:
                endWaiting()
                return .failure(CommandFailure(ConnectRun.Text.expired))
            case .failed(let message):
                endWaiting()
                return .failure(CommandFailure(message))
            }
        }
    }

    /// Stores the token, records the connection, sends once, schedules, and
    /// returns the frame's last lines. `failed` when the token could not be
    /// kept (nothing else is done then), the connection could not be saved, or
    /// the schedule did not install.
    static func complete(
        grant: ConnectRun.Grant, console: ConnectRun.Console, plan: AuditForwardInstall.Plan,
        secrets: SecretsEnvironment, steps: Steps
    ) -> (text: String, failed: Bool) {
        if case .failure(let failure) = steps.storeToken(Data(grant.token.utf8)) {
            return ("  \(CommandVocabulary.Glyph.stopped.rawValue) could not keep the token: \(failure.message)\n", true)
        }
        var text = ConnectRun.Text.connected(grant)
        let connection = ConsoleConnection(
            console: console.base.absoluteString, ingest: console.ingest.absoluteString,
            organization: grant.organization, device: grant.device, connectedAt: steps.now(),
            tokenSecret: ConnectRun.tokenSecret)
        var failed = false
        if steps.record(connection) == false {
            text += ConnectRun.Text.notRecorded
            failed = true
        }
        let sent = steps.forwardOnce(console.ingest)
        switch steps.schedule(plan) {
        case .failure(let failure):
            text += ConnectRun.Text.notScheduled(failure.message)
            failed = true
        case .success(let schedule):
            switch (sent, schedule) {
            case (.success, .installed): text += ConnectRun.Text.flowing
            case (.success, .installedUntilLogout): text += ConnectRun.Text.flowing + ConnectRun.Text.untilLogout
            case (.success, .crontab(let line)): text += ConnectRun.Text.sentOnce(crontab: line)
            case (.failure(let failure), .installed): text += ConnectRun.Text.firstSendFailed(failure.message)
            case (.failure(let failure), .installedUntilLogout):
                text += ConnectRun.Text.firstSendFailed(failure.message) + ConnectRun.Text.untilLogout
            case (.failure(let failure), .crontab(let line)):
                text += ConnectRun.Text.firstSendFailed(failure.message) + ConnectRun.Text.crontab(line)
            }
        }
        return (text + ConnectRun.Text.next, failed)
    }

    /// Stores `value` as `RV_CONSOLE_TOKEN`: environment delivery that no
    /// runtime profile lists, so it reaches no agent; only `rv audit
    /// forward` resolves it, into one header, on the host.
    static func storeToken(_ value: Data, secrets: SecretsEnvironment) -> Result<Void, CommandFailure> {
        let existing: Bool
        switch SecretsRun.configuration(secrets) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): existing = loaded.secret(named: ConnectRun.tokenSecret) != nil
        }
        return SecretsRun.set(
            name: ConnectRun.tokenSecret, value: value, definition: existing ? nil : .environment, agents: [],
            description: existing ? nil : "rv Console ingest token for this machine (rv connect)",
            environment: secrets, by: .unasked(.keyCommand)
        ).map { _ in () }
    }

    static func request(_ url: URL, body: Data) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("rv/\(ProductVersion.semver)", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// `open` (macOS) or `xdg-open`, with the page as one argument; false when
    /// neither ran, so rv prints the page to open by hand.
    static func openInBrowser(_ url: URL) -> Bool {
        #if os(macOS)
        let opener = "/usr/bin/open"
        #else
        let opener = "/usr/bin/xdg-open"
        #endif
        guard access(opener, X_OK) == 0 else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: opener)
        process.arguments = [url.absoluteString]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

extension ConnectFlow.Steps {
    static func live(hostName: String, home: HomeDirectory) -> ConnectFlow.Steps {
        let secrets = SecretsEnvironment.live(home: home)
        let configDirectory = secrets.configDirectory
        return ConnectFlow.Steps(
            storeToken: { ConnectFlow.storeToken($0, secrets: secrets) },
            record: { $0.save(configDirectory) },
            forwardOnce: { ingest in
                ConnectFlow.forwardOnce(
                    ingest: ingest, configDirectory: configDirectory, secrets: secrets, hostName: hostName, transport: .live)
            },
            schedule: { plan in
                #if os(macOS)
                return ConnectFlow.installAgent(plan, launchctl: ProcessLaunchctl())
                #else
                return ConnectFlow.installTimer(plan, systemctl: ProcessSystemctl())
                #endif
            },
            now: { Date() })
    }
}

extension ConnectFlow {
    /// One recorded forward pass to `ingest` with the token header.
    static func forwardOnce(
        ingest: URL, configDirectory: URL, secrets: SecretsEnvironment, hostName: String, transport: AuditForwardTransport
    ) -> Result<String, CommandFailure> {
        var options = AuditForwardRun.Options(url: ingest)
        switch AuditForwardRun.headers(
            to: ingest.absoluteString, flags: [header], managed: secrets.managed, destination: ingest,
            binding: .console(ingest: ingest),
            secrets: { SecretsConfiguration.load(configDirectory: secrets.configDirectory) }, resolver: secrets.resolver)
        {
        case .failure(let failure):
            AuditForwardRun.recordFailure(failure.message, destination: ingest, configDirectory: configDirectory)
            return .failure(failure)
        case .success(let resolved): options.headers = resolved
        }
        return AuditForwardRun.forwardRecording(
            options: options, configDirectory: configDirectory, hostName: hostName, transport: transport)
    }

    /// The systemd user timer `rv audit forward --install` writes on Linux,
    /// or the crontab line where no user manager answers.
    static func installTimer(
        _ plan: AuditForwardInstall.Plan, systemctl: some SystemctlApplying,
        lingers: (String) -> Bool = AuditForwardInstall.lingers
    ) -> Result<Schedule, CommandFailure> {
        AuditForwardInstall.installTimer(plan, systemctl: systemctl, lingers: lingers).map { timer in
            switch timer {
            case .installed(lingers: true): .installed
            case .installed(lingers: false): .installedUntilLogout
            case .noUserManager: .crontab(AuditForwardInstall.cronLine(plan))
            }
        }
    }

    /// Writes the LaunchAgent (`rv audit forward --install`) and loads it.
    static func installAgent(_ plan: AuditForwardInstall.Plan, launchctl: some LaunchctlApplying) -> Result<Schedule, CommandFailure> {
        switch AuditForwardInstall.install(plan) {
        case .failure(let failure): return .failure(failure)
        case .success: break
        }
        let domain = LaunchdDomain.gui(plan.userID)
        try? launchctl.bootout(domain: domain, label: AuditForwardInstall.label)
        do {
            try launchctl.bootstrap(domain: domain, plist: plan.agentURL)
        } catch {
            return .failure(CommandFailure(
                "wrote \(plan.agentURL.path) but launchctl could not load it; run launchctl bootstrap \(domain) \(plan.agentURL.path)"))
        }
        return .success(.installed)
    }
}
