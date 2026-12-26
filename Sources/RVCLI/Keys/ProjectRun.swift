import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVSecrets
import RVTheme
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `rv run npm run dev`, with no flags, in a project: the app gets the keys
/// the project's `.env.schema` lists. The person who types it gets real
/// values; an agent gets stand-ins, and rv adds the real keys on the way
/// out (approved page, 21 Dec 2026).
enum ProjectRun {
    /// Who typed it. Anything rv can't tell is an agent.
    enum Caller: Equatable, Sendable { case person, agent }

    static func caller(interactive: Bool, marked: Bool, agentAbove: Bool) -> Caller {
        interactive && marked == false && agentAbove == false ? .person : .agent
    }

    /// Why a listed key is not in the command's environment.
    enum Without: Equatable, Sendable {
        case missing
        /// It is only in one of the project's own files.
        case inFile
        /// A stand-in can't replace it (a database password).
        case needsReal
        case personOnly
    }

    /// What one run gives the command.
    struct Plan: Equatable, Sendable {
        var project: String
        /// Names given, in the list's order.
        var given: [String] = []
        var without: [(name: String, why: Without)] = []
        /// Services whose own library goes around rv's address.
        var goesAround: [String] = []

        static func == (lhs: Plan, rhs: Plan) -> Bool {
            lhs.project == rhs.project && lhs.given == rhs.given && lhs.goesAround == rhs.goesAround
                && lhs.without.map(\.name) == rhs.without.map(\.name) && lhs.without.map(\.why) == rhs.without.map(\.why)
        }
    }

    static func plan(
        _ project: ProjectKeys, kept: SecretsConfiguration, caller: Caller, inFiles: Set<String>, libraries: Set<String>
    ) -> Plan {
        var plan = Plan(project: project.name)
        for key in project.keys {
            guard let definition = kept.secret(named: key.name) else {
                if key.isOptional == false { plan.without.append((key.name, inFiles.contains(key.name) ? .inFile : .missing)) }
                continue
            }
            switch caller {
            case .person: plan.given.append(key.name)
            case .agent:
                if definition.stages(forAgent: nil) == false {
                    plan.without.append((key.name, .personOnly))
                } else if definition.delivery == .environment {
                    plan.without.append((key.name, .needsReal))
                } else {
                    plan.given.append(key.name)
                    let service = KeyBook.service(named: key.name)
                    if libraries.contains(service.id), plan.goesAround.contains(service.title) == false {
                        plan.goesAround.append(service.title)
                    }
                }
            }
        }
        return plan
    }

    // MARK: Words

    /// `  ✓ 5 keys for shop  real values, Stripe is test`, then what the
    /// command goes without and what to type.
    static func lines(_ plan: Plan, caller: Caller, kinds: [String], ink: Ink) -> [String] {
        let count = plan.given.count
        let project = KeysBoard.field(plan.project)
        let how = ([caller == .person ? "real values" : "stand-ins, rv adds the real ones"] + kinds).joined(separator: ", ")
        var lines: [String] = []
        if count > 0 {
            lines.append("  \(ink.done) \(count) key\(count == 1 ? "" : "s") for \(project)  \(ink.detail(how))")
        }
        for (name, why) in plan.without {
            let service = KeyBook.service(named: name)
            let title = KeysBoard.field(service.title)
            switch why {
            case .inFile: continue
            case .missing:
                lines.append("  \(ink.warn(KeysBoard.triangle)) \(title) is missing")
                lines.append("    \(ink.hintMark) \(ink.command("rv keys add \(KeysBoard.typed(service))"))")
            case .needsReal:
                lines.append("  \(ink.warn(KeysBoard.triangle)) \(title) only works with its real value, so this runs without it")
            case .personOnly:
                lines.append("  \(ink.warn(KeysBoard.triangle)) \(title) is only yours, so this runs without it")
            }
        }
        for title in plan.goesAround {
            lines.append(
                "  \(ink.warn(KeysBoard.triangle)) \(KeysBoard.field(title))'s own library goes around rv, so its calls will fail here")
        }
        if plan.goesAround.isEmpty == false || plan.without.contains(where: { $0.why == .needsReal || $0.why == .personOnly }) {
            lines.append("    " + ink.detail("The real values are there when a person runs it in their own terminal."))
        }
        return lines
    }

    // MARK: Libraries

    /// Libraries that send to one address whatever rv sets, by service, and
    /// the package names they go by.
    static let fixedLibraries: [String: [String]] = ["stripe": ["stripe"], "twilio": ["twilio"]]
    private static let manifests = [
        "package.json", "requirements.txt", "pyproject.toml", "Pipfile", "Gemfile", "go.mod", "composer.json",
    ]

    /// The services in `fixedLibraries` this project's own manifests name.
    static func libraries(in root: URL) -> Set<String> {
        let texts = manifests.compactMap { name -> String? in
            let file = root.appendingPathComponent(name, isDirectory: false)
            guard let handle = try? FileHandle(forReadingFrom: file), let data = try? handle.read(upToCount: 512 * 1024) else { return nil }
            return String(decoding: data, as: UTF8.self).lowercased()
        }
        return Set(fixedLibraries.filter { _, names in
            names.contains { name in
                texts.contains { text in
                    text.range(of: "(^|[^a-z0-9_-])\(name)([^a-z0-9_-]|$)", options: .regularExpression) != nil
                }
            }
        }.keys)
    }

    // MARK: Run

    struct Seams: Sendable {
        var caller: Caller
        /// The agent above, as its person knows it; nil when none is known
        /// (a CI job), and then nobody is told what is missing.
        var agent: String?
        var notify: @Sendable (String) -> Void = SpendNotice.post
        var say: @Sendable (String) -> Void
        var ask: @Sendable (InkChoice) -> Int
        /// Becomes the command. Returns only when it could not start.
        var become: @Sendable (_ executable: String, _ arguments: [String], _ environment: [String: String]) -> SecretRunRefusal
        /// Runs it with stand-ins for `names`.
        var standIns: @Sendable (_ names: [String], _ project: String) -> Result<Int32, SecretRunRefusal>
    }

    static func run(
        _ command: [String], secrets: SecretsEnvironment, environment: [String: String], directory: URL, home: URL, ink: Ink,
        seams: Seams
    ) -> Result<Int32, SecretRunRefusal> {
        guard let name = command.first else { return .failure(.emptyCommand) }
        let project: ProjectKeys
        switch ProjectKeys.find(from: directory, home: home) {
        case .found(let found): project = found
        case .unreadable(let file, let why):
            return .failure(.configuration("rv can't read \(KeysBoard.field(file.lastPathComponent)) here: \(KeysBoard.field(why))"))
        case .none:
            guard seams.caller == .person,
                let written = EnvSchema.offer(from: directory, home: home, configDirectory: secrets.configDirectory, ink: ink, say: seams.say, ask: seams.ask)
            else { return .failure(.noList) }
            project = written
        }
        guard let executable = SecretRunCommand.resolve(name, path: environment["PATH"], directory: directory.path) else {
            return .failure(.commandNotFound(name))
        }
        let configuration: SecretsConfiguration
        switch SecretsConfiguration.load(configDirectory: secrets.configDirectory) {
        case .failure(let error): return .failure(.configuration(error.message))
        case .success(let loaded): configuration = loaded
        }
        KeyProjects.see(project.root, secrets.configDirectory)
        let live = KeyProjects.live(in: project.root.path, secrets.configDirectory)
        let inFiles = Set(ProjectEnvFiles.keys(in: project.root).map(\.name))
        let plan = plan(
            project, kept: configuration, caller: seams.caller, inFiles: inFiles,
            libraries: seams.caller == .agent ? libraries(in: project.root) : [])
        switch seams.caller {
        case .agent:
            if let agent = seams.agent {
                BoxKeyNotice.missing(
                    plan.without.filter { $0.why == .missing }.map(\.name), agent: agent, project: project.root.path,
                    configDirectory: secrets.configDirectory, notify: seams.notify)
            }
            for line in lines(plan, caller: .agent, kinds: kinds(plan.given, live: live, values: [:], kept: configuration), ink: ink) { seams.say(line) }
            if plan.given.isEmpty { return .failure(seams.become(executable, command, environment)) }
            return seams.standIns(plan.given, project.root.path)
        case .person:
            let definitions = plan.given.compactMap { configuration.usingLive(live).secret(named: $0) }
            let released: [ReleasedSecret]
            switch SecretRelease(resolver: secrets.resolver, managed: secrets.managed, now: secrets.now).release(definitions, to: .stdioServer) {
            case .failure(let refusal): return .failure(.lease(refusal.launchMessage))
            case .success(let values): released = values
            }
            var values: [String: String] = [:]
            for secret in released { values[secret.definition.name] = secret.text }
            for line in lines(plan, caller: .person, kinds: kinds(plan.given, live: live, values: values, kept: configuration), ink: ink) { seams.say(line) }
            return .failure(seams.become(executable, command, environment.merging(values) { _, kept in kept }))
        }
    }

    /// `Stripe is test`, for each key that comes in a pair or says so itself.
    static func kinds(_ names: [String], live: [String], values: [String: String], kept: SecretsConfiguration) -> [String] {
        names.compactMap { name in
            let isLive: Bool
            if live.contains(name), kept.secret(named: KeyPair.live(name)) != nil {
                isLive = true
            } else if let says = values[name].flatMap(KeyPair.saysLive) {
                isLive = says
            } else if kept.secret(named: KeyPair.live(name)) != nil {
                isLive = false
            } else {
                return nil
            }
            return "\(KeysBoard.field(KeyBook.service(named: name).title)) is \(isLive ? "live" : "test")"
        }
    }

    /// `execve`, so the app has this terminal, its signals and its exit code
    /// to itself, and rv holds no copy of the values.
    static func become(_ executable: String, _ arguments: [String], _ environment: [String: String]) -> SecretRunRefusal {
        let argv = arguments.map { strdup($0) } + [nil]
        let envp = environment.keys.sorted().map { strdup("\($0)=\(environment[$0] ?? "")") } + [nil]
        execve(executable, argv, envp)
        let code = errno
        for pointer in argv + envp { free(pointer) }
        return .spawnFailed(String(cString: strerror(code)))
    }

    /// In this process, for this terminal.
    static func live(_ command: [String], home: HomeDirectory) -> Result<Int32, SecretRunRefusal> {
        let environment = ProcessInfo.processInfo.environment
        let ctx = CommandContext.current(command: "run", json: false, robot: false, plain: false, noColor: false)
        let screen = ProtectScreen(ctx: ctx)
        let marked = AgentHostMarkers.underAnAgent(in: environment)
        let agentAbove = CallingAgentProcess.isAbove()
        let caller = caller(
            interactive: isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1,
            marked: marked || (environment["CI"] ?? "").isEmpty == false, agentAbove: agentAbove)
        let agent = marked || agentAbove
            ? AgentHostMarkers.callingHosts(in: environment).map(\.rawValue).sorted().first ?? "An agent" : nil
        let directory = FileManager.default.currentDirectoryPath
        return run(
            command, secrets: .live(home: home), environment: environment, directory: URL(fileURLWithPath: directory, isDirectory: true),
            home: URL(fileURLWithPath: home.rawValue, isDirectory: true), ink: screen.ink,
            seams: Seams(
                caller: caller, agent: agent, say: { RunCommandRun.writeStderr($0) }, ask: { $0.ask() }, become: become,
                standIns: { names, project in
                    SecretRunContext.production(
                        environment: environment, directory: directory, notice: { RunCommandRun.writeStderr($0) }
                    ).flatMap { context in
                        var context = context
                        context.project = project
                        return SecretRun.execute(SecretRunRequest(secrets: names, all: false, command: command), context: context)
                    }
                }))
    }
}
