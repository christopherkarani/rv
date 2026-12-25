#if os(macOS) || os(Linux)
import Foundation
import RVDomain
import RVEgress
#if canImport(Darwin)
import Darwin
#else
import CRVLinux
import Glibc
#endif

/// A launch in the lighter box: on Linux, where a machine can't run the
/// box's VM. The agent is a program of this machine inside `LinuxAgentCage`.
/// The project's private copy, the masked keys, the proxy and the landing
/// are the ones every box has.
struct AgentCageProfile: Sendable, Equatable {
    /// The project. The agent works in the box's copy of it.
    let workspacePath: String
}

/// Checks a launch in the lighter box. `home` is where the agent's own home
/// for this run will be.
func prepareAgentCage(
    _ plan: IsolationPlan, _ command: IsolatedCommand, resourceProfile: RuntimeResourceProfile?, home: String?
) -> Result<IsolatedLaunchRequest, IsolationApplyError> {
    guard case .contained = plan.mode else { return .failure(.profileNotApplicable) }
    guard AgentCageStart.isOffered else { return .failure(.backendUnavailable) }
    guard let workspace = plan.workspace else { return .failure(.containedGuaranteesUnsupported) }
    guard geteuid() != 0 else { return .failure(.resourceStagingFailed("the lighter box as root")) }
    if let resourceProfile, resourceProfile.grantsHostPaths {
        return .failure(.resourceStagingFailed(
            "resource profile \(resourceProfile.id), which shares files of this computer,"))
    }
    guard let home else { return .failure(.resourceStagingFailed("the folder for the agent's own home")) }
    let resolved: String
    do { resolved = try existingResolvedWorkspacePath(workspace) } catch { return .failure(error) }
    let profile = resourceProfile ?? RuntimeResourceProfile(id: "box", projects: [resolved])
    guard let request = IsolatedLaunchRequest(
        plan: plan, command: command, launch: .agentCage(AgentCageProfile(workspacePath: resolved)),
        resources: RuntimeResourceManifest(profile, home: home), legacyAgentIntegration: false)
    else { return .failure(.backendMismatch) }
    return .success(request)
}

/// One start of `rv-isolation-exec`, as `SupervisedStart` takes it.
struct AgentCageStart {
    let path: String
    let arguments: [String]
    let environment: [String]
    /// The box's copy of the project.
    let directory: String

    /// Whether this build of rv has the lighter box. A Mac has none.
    static var isOffered: Bool {
        #if os(Linux)
        LinuxBoxSupport.isOpen(.cageFallback)
        #else
        false
        #endif
    }
}

#if os(Linux)
extension AgentCageStart {
    /// Makes the agent's home and says how to start it. On a failure the
    /// caller removes the home.
    static func make(
        _ spec: LaunchSpec, cage profile: AgentCageProfile, bindings: LaunchBindings, copy: String, nonce: String
    ) -> Result<AgentCageStart, IsolationApplyError> {
        let request = spec.request
        let host = ProcessInfo.processInfo.environment
        guard let resources = request.resources, case .path(let copy) = posixRealpathRead(copy),
            let configuration = bindings.configuration?.path ?? host["HOME"].map({ "\($0)/.config/rv" }),
            case .path(let configuration) = posixRealpathRead(configuration),
            let accountHome = BoxAgentLaunchStaging.passwdHome(), case .path(let home) = posixRealpathRead(accountHome)
        else { return .failure(.lifetimeBoundaryFailed) }
        guard let named = bindings.helper ?? SecretRunLauncher.path(),
            case .success(let helper) = resolvedIsolationExecPath(
                override: URL(fileURLWithPath: named), workspacePath: profile.workspacePath)
        else { return .failure(.resourceStagingFailed("\(IsolationBackends.isolationExecName) beside rv")) }
        guard let proxy = bindings.egressPort.flatMap(UInt16.init(exactly:)) else {
            return .failure(.resourceStagingFailed("rv's proxy, the box's only way to the internet,"))
        }
        if case .failure(let staging) = resources.stage(forAgent: spec.stagingAgent?.rawValue) {
            return .failure(.resourceStagingFailed(staging.detail))
        }

        let place = AgentCageTools.Place(
            home: home, project: profile.workspacePath, copy: copy, configuration: configuration)
        let executable = AgentCageTools.inBox(request.command.executable, place)
        let tools = AgentCageTools.find(hostPATH: host["PATH"], executable: executable, place: place)
        var cage = LinuxAgentCage(
            project: copy, agentHome: resources.privateHome, extraReadable: tools.readable, proxyPort: proxy)
        cage.relayPorts = [bindings.gatewayPort].compactMap { $0.flatMap(UInt16.init(exactly:)) }
        cage.box = nonce

        var staged: [(name: String, value: String)] = []
        if let agent = BoxAgentLaunchStaging.agent(
            executable: request.command.executable, arguments: request.command.arguments) {
            BoxAgentLaunchStaging.stage(
                agent: agent, lease: bindings.keychain, boxHome: resources.privateHome, workspace: copy,
                projectPathInBox: copy)
            if agent == .claude {
                // One sign-in for every box, as in the VM. Claude alone reads
                // and writes what is in the folder.
                let login = BoxClaudeLogin.hostFolder(
                    stateRoot: MicroVMHelper.stateRoot(configuration: configuration, guest: .linux))
                guard BoxFolder.with("microvm/claude-login", in: configuration, making: .private, { _ in true }) else {
                    return .failure(.resourceStagingFailed("the folder with Claude's sign-in"))
                }
                cage.extraWritable = [login]
                staged = [(BoxClaudeLogin.storageVariable, login)]
            }
        }
        // The catalogue of what no box reaches, and rv's own folder. Three
        // folders in that one are this box's.
        let protected = Set(ContainedSensitivePaths.denyPaths(hostHome: home, excluding: []) + [
            configuration, profile.workspacePath,
        ])
        if let refusal = cage.validate(
            protecting: protected, home: home, ownFolders: [copy, resources.privateHome] + cage.extraWritable) {
            return .failure(.resourceStagingFailed(why(refusal)))
        }

        let values = containedRuntimeEnvironment(
            workspace: copy, io: request.io, resources: resources, egressProxyPort: bindings.egressPort,
            egressProxyCredential: bindings.egressCredential, keychain: bindings.keychain,
            productive: ProductiveWorkspaceResolution(pathValue: tools.path))
        var base: [String: String] = [:]
        for entry in values {
            guard let mark = entry.firstIndex(of: "=") else { continue }
            let name = String(entry[..<mark])
            // The helper runs before the cage applies, and would act on these.
            guard LinuxAgentCage.isLoaderVariable(name) == false else { continue }
            base[name] = String(entry[entry.index(after: mark)...])
        }
        for (name, value) in staged { base[name] = value }
        base["SHELL"] = shell(base["SHELL"], readable: LinuxAgentCage.systemReadRoots + tools.readable)
        let proxyURL = egressProxyURL(port: Int(proxy), credential: bindings.egressCredential)
        switch cage.environment(base: base, proxyURL: proxyURL) {
        case .failure(let refusal):
            return .failure(.resourceStagingFailed(why(refusal)))
        case .success(let environment):
            return .success(AgentCageStart(
                path: helper,
                arguments: [helper] + cage.arguments(
                    executable: executable, argv: [executable] + request.command.arguments),
                environment: environment.map { "\($0.key)=\($0.value)" }.sorted(), directory: copy))
        }
    }

    private static func why(_ refusal: LinuxAgentCage.Refusal) -> String { "a box where \(refusal.reason)" }

    /// The person's shell where the agent can run it.
    private static func shell(_ named: String?, readable: [String]) -> String {
        if let named, let real = posixRealpath(named), readable.contains(where: { real.hasPrefix($0 + "/") }) {
            return named
        }
        return FileManager.default.isExecutableFile(atPath: "/bin/bash") ? "/bin/bash" : "/bin/sh"
    }

    /// The limits a cage on the Mac has (`rv-pty-claim`), on a helper that
    /// has not started yet; everything in the box inherits them. False when
    /// the kernel refuses one.
    static func limit(_ pid: pid_t, to limits: CageProcessLimits) -> Bool {
        var caps: [(resource: __rlimit_resource, cap: UInt64)] = [
            (RLIMIT_CORE, 0), (RLIMIT_NOFILE, limits.openFiles), (RLIMIT_FSIZE, limits.fileSizeBytes),
        ]
        if let seconds = limits.cpuSeconds { caps.append((RLIMIT_CPU, seconds)) }
        return caps.allSatisfy { rv_linux_lower_limit(pid, Int32($0.resource.rawValue), $0.cap) == 0 }
    }
}
#endif

/// How a run in the lighter box ends.
///
/// Its programs can leave the run's process group, so killing that group
/// leaves some of them running. Only the helper that caged them finds all of
/// them. It is asked (`SIGTERM`, or `SIGHUP` for a closed terminal), lets
/// them end, kills the rest, and says on the handshake pipe that none is
/// left. rv lands nothing of a run that did not say so.
enum AgentCageEnd {
    /// The helper gives programs 2 seconds, then up to 5 for what a kill
    /// takes.
    static let limit: TimeInterval = 7.25

    /// Asks the helper and waits for it to exit, without collecting it.
    static func ask(_ leader: pid_t, limit: TimeInterval) {
        guard leader > 1, kill(leader, SIGTERM) == 0 else { return }
        // One that has not started, or that a terminal stopped, hears it too.
        _ = kill(leader, SIGCONT)
        let deadline = Date().addingTimeInterval(limit)
        while sessionLeaderHasExited(leader) == false, processIsGone(leader) == false, Date() < deadline {
            usleep(10_000)
        }
    }

    /// Whether what is left in the handshake pipe, once the helper is gone,
    /// says that nothing of the box runs.
    static func saidOver(_ rest: Data, nonce: String) -> Bool { rest == Data(nonce.utf8) }
}
#endif
