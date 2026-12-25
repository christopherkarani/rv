import Foundation
import RVDomain
import RVEgress
import RVPolicy

/// The guest operating system of a VM launch.
public enum MicroVMGuest: String, Sendable, Equatable, Codable {
    /// A Linux VM booted from an OCI image (`rv-microvm`).
    case linux
    /// A macOS VM cloned from an image built by `rv-macvm prepare`.
    case macOS
}

/// Caller-selected VM launch: the guest, its image and optional VM size.
///
/// The guest is a fresh VM with no network interface, the protected
/// workspace volume shared at the same path, and only the runtime's egress
/// proxy and secret gateway relayed to guest loopback. A Linux guest boots
/// an OCI image; a macOS guest boots a clone of a prepared image and runs
/// the command under rv's workspace control rules (Seatbelt in the guest).
/// Unset sizes take the helper's defaults.
public struct MicroVMLaunchOptions: Sendable, Equatable, Codable {
    public static let cpuRange = 1...64
    public static let memoryRangeMiB = 256...1_048_576
    public static let maxImageBytes = 512
    /// macOS guests need at least this much memory to boot.
    public static let macOSMinimumMemoryMiB = 4096
    public static let macOSImageNameBytes = 63

    public let image: String
    public let guest: MicroVMGuest
    public let cpus: Int?
    public let memoryMiB: Int?
    /// Linux: a person is at the run's terminal, for `rv-microvm run
    /// --ask-ports` to ask before a box port opens on this computer.
    public private(set) var asksPorts = false

    /// Nil for an image that is empty, too long, not printable ASCII, or
    /// starts with `-`, or for a size out of range. `rv-microvm` performs
    /// the full reference grammar check; this only keeps the argv sane.
    /// A macOS image is a prepared image name (lowercase letters, digits
    /// and `-`) and needs ``macOSMinimumMemoryMiB``.
    public init?(image: String, guest: MicroVMGuest = .linux, cpus: Int? = nil, memoryMiB: Int? = nil) {
        guard Self.isAcceptableImage(image, guest: guest),
            cpus.map(Self.cpuRange.contains) ?? true,
            memoryMiB.map(Self.memoryRangeMiB.contains) ?? true,
            guest == .linux || (memoryMiB ?? Self.macOSMinimumMemoryMiB) >= Self.macOSMinimumMemoryMiB
        else { return nil }
        self.image = image
        self.guest = guest
        self.cpus = cpus
        self.memoryMiB = memoryMiB
    }

    /// The same launch with someone at its terminal.
    public func askingPorts() -> MicroVMLaunchOptions {
        var asking = self
        asking.asksPorts = guest == .linux
        return asking
    }

    private enum CodingKeys: String, CodingKey {
        case image, guest, cpus, memoryMiB, asksPorts
    }

    /// An absent guest is Linux, the original wire format.
    public init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: AnyKey.self).allKeys.map(\.stringValue)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard Set(keys).isSubset(of: ["image", "guest", "cpus", "memoryMiB", "asksPorts"]),
            let options = MicroVMLaunchOptions(
                image: try container.decode(String.self, forKey: .image),
                guest: try container.decodeIfPresent(MicroVMGuest.self, forKey: .guest) ?? .linux,
                cpus: try container.decodeIfPresent(Int.self, forKey: .cpus),
                memoryMiB: try container.decodeIfPresent(Int.self, forKey: .memoryMiB)
            )
        else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "invalid micro-VM options")
            )
        }
        let asks = try container.decodeIfPresent(Bool.self, forKey: .asksPorts) ?? false
        self = asks ? options.askingPorts() : options
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(image, forKey: .image)
        if guest != .linux { try container.encode(guest, forKey: .guest) }
        try container.encodeIfPresent(cpus, forKey: .cpus)
        try container.encodeIfPresent(memoryMiB, forKey: .memoryMiB)
        if asksPorts { try container.encode(true, forKey: .asksPorts) }
    }

    private static func isAcceptableImage(_ image: String, guest: MicroVMGuest) -> Bool {
        guard let first = image.unicodeScalars.first, first != "-",
            image.utf8.count <= maxImageBytes
        else { return false }
        switch guest {
        case .linux:
            return image.unicodeScalars.allSatisfy { (0x21...0x7e).contains($0.value) }
        case .macOS:
            // Same grammar as `MacVMImageName` in `Packages/rv-microvm`.
            return image.utf8.count <= macOSImageNameBytes
                && image.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
        }
    }

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

/// Prepared micro-VM launch: the strictly resolved workspace it shares and
/// the caller's options.
struct MicroVMProfile: Sendable, Equatable {
    let workspacePath: String
    let options: MicroVMLaunchOptions
}

/// The VM helpers: `rv-microvm` (Linux) and `rv-macvm` (macOS).
public enum MicroVMHelper {
    public static let executableName = "rv-microvm"
    /// Carries the guest Seatbelt profile to `rv-macvm`. Must match
    /// `MacVMRunner.profileVariable` in `Packages/rv-microvm`.
    public static let guestProfileVariable = "RV_MACVM_GUEST_PROFILE"

    public static func executableName(for guest: MicroVMGuest) -> String {
        switch guest {
        case .linux: executableName
        case .macOS: "rv-macvm"
        }
    }

    /// `~/.config/rv/microvm` (kernel, init filesystem, image cache) or
    /// `~/.config/rv/macvm` (prepared macOS images, per-run clones).
    public static func stateRoot(home: String, guest: MicroVMGuest = .linux) -> String {
        stateRoot(configuration: "\(home)/.config/rv", guest: guest)
    }

    /// The same under another rv configuration folder.
    static func stateRoot(configuration: String, guest: MicroVMGuest) -> String {
        switch guest {
        case .linux: "\(configuration)/microvm"
        case .macOS: "\(configuration)/macvm"
        }
    }

    /// The state root of a session whose rv folder is `session`. On Linux
    /// that is where it is, whatever HOME says.
    static func stateRoot(session: URL?, home: String, guest: MicroVMGuest) -> String {
        #if os(Linux)
        if let session { return stateRoot(configuration: session.path, guest: guest) }
        #endif
        return stateRoot(home: home, guest: guest)
    }

    /// Where rv keeps the box VM's kernel, images and disks: the folder a
    /// host started from here uses. Nil when HOME can't be used.
    package static func currentStateRoot() -> String? {
        HomeDirectory.processConfigDirectory().map { stateRoot(configuration: $0.path, guest: .linux) }
    }

    /// Why this command can't have a VM here. On Linux a VM is always the
    /// project's box, and that boots only rv's own image.
    static func refusal(isBoxSeat: Bool) -> IsolationApplyError? {
        #if os(Linux)
        guard isBoxSeat else { return .resourceStagingFailed("this image (on Linux a box boots only rv's own)") }
        #endif
        return nil
    }

    /// An empty system folder no rv helper is installed under: the
    /// workspace to name where none is open.
    package static let noWorkspace = "/var/empty"

    /// Same rules as `rv-pty-claim`: next to the running binary or in a
    /// build tree, never an environment override, never in the workspace.
    /// Nil on Linux while a box can't run there, and always for macOS guests.
    public static func locate(workspace: String, guest: MicroVMGuest = .linux) -> String? {
        #if os(Linux)
        guard guest == .linux, LinuxBoxSupport.isOpen(.workspaceRun) else { return nil }
        #endif
        #if os(macOS) || os(Linux)
        return resolvedHelperPath(named: executableName(for: guest), workspace: workspace)
        #else
        return nil
        #endif
    }
}

/// Seatbelt profile the macOS guest agent applies to the command: the host
/// cage's workspace control rules (hooks, `.rv`, `.config/rv`, git config
/// and the `.git`/`.config` entries), so a guest cannot plant what the
/// host later executes or trusts. Everything else in the guest is allowed:
/// the VM is the boundary. LaunchServices is denied because it starts an
/// opened app outside the caller's sandbox, where it could write them.
/// Hard links and clones are denied as in the host cage: `file-write*` does
/// not cover them, so `ln x .mcp.json` would otherwise plant a control path.
func macOSGuestSandboxProfile(workspacePath: String) -> String {
    "(version 1)\n(allow default)\n(deny lsopen)\n(deny appleevent-send)\n(deny file-link)\n(deny file-clone)\n"
        + workspaceControlDenies(workspacePath: workspacePath)
}

/// envp of the helper: a macOS guest also gets its sandbox profile, by
/// environment so it never shows in argv.
func microVMHelperEnvironment(_ environment: [String], profile: MicroVMProfile) -> [String] {
    guard profile.options.guest == .macOS else { return environment }
    return environment + [
        "\(MicroVMHelper.guestProfileVariable)=\(macOSGuestSandboxProfile(workspacePath: profile.workspacePath))"
    ]
}

extension RuntimeResourceProfile {
    /// Whether the profile grants host paths (links, read/write trees,
    /// credential files). A VM guest sees only the workspace, so a VM
    /// launch refuses such a profile.
    package var grantsHostPaths: Bool {
        executableLinks.isEmpty == false
            || readFiles.isEmpty == false
            || readTrees.isEmpty == false
            || writeTrees.isEmpty == false
            || credentials.isEmpty == false
    }
}

/// Contained launch in a micro-VM. Pure checks first, then the same
/// workspace resolution and inode-alias scan the Seatbelt path runs.
///
/// Resource profiles may carry environment, keychain and secret entries,
/// which reach the guest as environment. Grants of host paths (links,
/// read/write trees, credential files) are refused: the guest sees only
/// the workspace.
func prepareMicroVM(
    _ plan: IsolationPlan,
    _ command: IsolatedCommand,
    options: MicroVMLaunchOptions,
    resourceProfile: RuntimeResourceProfile? = nil
) -> Result<IsolatedLaunchRequest, IsolationApplyError> {
    guard case .contained = plan.mode else {
        return .failure(.profileNotApplicable)
    }
    if let profile = resourceProfile {
        if profile.grantsHostPaths {
            return .failure(.resourceStagingFailed(
                "resource profile \(profile.id) grants host paths, which micro-VM launches cannot share"
            ))
        }
    }
    guard let workspace = plan.workspace else {
        return .failure(.containedGuaranteesUnsupported)
    }
    let resolved: String
    switch existingResolvedWorkspacePath(workspace) {
    case .failure(let error):
        return .failure(error)
    case .success(let path):
        resolved = path
    }
    // The guest writes the shared tree directly; a hard link to an outside
    // inode would let it write that file too. On Linux it gets a copy, whose
    // files have no other names (`ProjectCopying`).
    #if os(macOS)
    if case .failure(let error) = rejectWorkspaceInodeAlias(resolved) {
        return .failure(error)
    }
    #endif
    guard
        let request = IsolatedLaunchRequest(
            plan: plan,
            command: command,
            launch: .microvm(MicroVMProfile(workspacePath: resolved, options: options)),
            resources: resourceProfile.map(RuntimeResourceManifest.init),
            legacyAgentIntegration: false
        )
    else {
        return .failure(.backendMismatch)
    }
    return .success(request)
}

struct MicroVMSpawnCommand: Equatable {
    let path: String
    let arguments: [String]
}

/// argv that starts one `rv-microvm run`. A terminal launch goes through
/// the claim helper exactly like Seatbelt. Guest environment values never
/// appear here: only their names (`--forward-env`). `homeStage` is the
/// launch's ``BoxHomeStage`` token, passed only with a box seat, like
/// `gatewayPort` (rv's secret gateway, which gh in the box reaches through
/// ``BoxGitHubRelay``; passed only when it is also relayed). `addons`
/// (``BoxAddons``) are attached on a box seat only, and raise its memory.
/// `source` is the folder a box's files come from where it is not the
/// workspace itself (Linux, `WorkspaceBoundary.boxRoot`).
func microVMSpawnCommand(
    helper: String,
    claim: (path: String, slave: String)?,
    profile: MicroVMProfile,
    stateRoot: String,
    relayPorts: [Int],
    forwardedNames: [String],
    nonce: String,
    command: IsolatedCommand,
    homeStage: String? = nil,
    gatewayPort: Int? = nil,
    addons: [BoxAgentImage.Addon] = [],
    source: String? = nil
) -> MicroVMSpawnCommand {
    var arguments: [String] = []
    let path: String
    if let claim {
        path = claim.path
        arguments = [claim.path, claim.slave]
    } else {
        path = helper
    }
    arguments += [
        helper, "run",
        "--root", stateRoot,
        "--image", profile.options.image,
        "--workspace", profile.workspacePath,
    ]
    let seat = microVMBoxSeat(profile: profile, command: command)
    // Add-ons ride only on a box seat; they bring their own memory floor.
    let attached = seat == nil ? [] : addons
    if let cpus = profile.options.cpus { arguments += ["--cpus", String(cpus)] }
    if let memory = BoxAddons.memoryMiB(base: profile.options.memoryMiB, addons: attached) {
        arguments += ["--memory-mib", String(memory)]
    }
    if let seat {
        arguments += ["--box-id", seat.id.rawValue, "--box-agent", seat.agent]
        if let source { arguments += ["--source", source] }
        if let homeStage, BoxHomeStage.isToken(homeStage) { arguments += ["--box-home-stage", homeStage] }
        if let gatewayPort, relayPorts.contains(gatewayPort) { arguments += ["--gateway-port", String(gatewayPort)] }
        for mount in BoxAddons.mounts(attached) { arguments += ["--addon", mount.argument] }
        if profile.options.asksPorts { arguments.append("--ask-ports") }
    }
    for port in relayPorts { arguments += ["--relay-port", String(port)] }
    for name in forwardedNames { arguments += ["--forward-env", name] }
    arguments += ["--handshake-fd", "3", "--nonce", nonce, "--", command.executable]
    arguments += command.arguments
    return MicroVMSpawnCommand(path: path, arguments: arguments)
}

/// A launch of rv's agent image is a boxed agent run (plan pieces 1.3-1.6):
/// `rv-microvm` gives the project its warm VM, a private copy of the
/// project on a persistent disk, a persistent home and build disk, and the
/// agent a seat in it. Any other image keeps the one-shot VM that shares
/// the workspace. Nil unless the command is the image's own agent binary.
/// Linux has no one-shot VM: there every command from the image has a seat,
/// one that is no agent's as `boxCommandSeat`.
func microVMBoxSeat(
    profile: MicroVMProfile, command: IsolatedCommand, image: BoxAgentImage = .current
) -> (id: BoxProjectID, agent: String)? {
    guard profile.options.guest == .linux, profile.options.image == image.reference,
        let id = BoxProjectIdentity.id(forCanonicalProject: profile.workspacePath)
    else { return nil }
    if let agent = image.agent(forHostExecutable: command.executable), agent.guestPath == command.executable {
        return (id, agent.command)
    }
    #if os(Linux)
    return (id, boxCommandSeat)
    #else
    return nil
    #endif
}

/// The seat of a command that is no agent.
let boxCommandSeat = "shell"

/// Must match `GuestEnvironment.forwardedPrefix` in `Packages/rv-microvm`.
let microVMForwardedPrefix = "RV_GUEST_"

#if os(macOS) || os(Linux)
struct MicroVMRuntimeEnvironment: Equatable {
    /// envp of the `rv-microvm` process.
    let environment: [String]
    /// Names `rv-microvm` copies into the guest.
    let forwardedNames: [String]
}

/// Environment for `rv-microvm`: its own minimal host environment plus the
/// guest values it forwards by name. Guest values are the runtime's proxy
/// binding, resource-profile environment, and keychain/secret entries,
/// under the same name and value rules as the Seatbelt cage: a staged
/// keychain/secret entry replaces a profile value of the same name, so the
/// guest receives the staged value rather than a host copy. Runtime-managed
/// names (PATH, HOME, ...) and other proxy names are never forwarded: the
/// guest image defines them. Each guest value travels as
/// `RV_GUEST_<NAME>` so it never configures the entitled helper itself.
func microVMRuntimeEnvironment(
    hostEnvironment: [String: String],
    resources: RuntimeResourceManifest?,
    egressProxyPort: Int?,
    egressProxyCredential: EgressProxyCredential?,
    keychain: [(name: String, value: String)]
) -> MicroVMRuntimeEnvironment {
    var guest: [(String, String)] = []
    var profileNames = Set<String>()
    var stagedNames = Set<String>()
    func acceptable(_ name: String, _ value: String) -> Bool {
        ContainedEnvironmentPolicy.isValidName(name)
            && ContainedEnvironmentPolicy.isSaneValue(value)
            && value.utf8.count <= 8_192
            && ContainedEnvironmentPolicy.isManagedByRuntime(name) == false
            && name.uppercased().hasSuffix("_PROXY") == false
    }
    func forward(_ name: String, _ value: String) {
        guard acceptable(name, value), profileNames.insert(name).inserted else { return }
        guest.append((name, value))
    }
    for entry in resources?.profile.environment ?? [] {
        switch entry.resolvedSource {
        case .hostVariable(let variable):
            if let value = hostEnvironment[variable] { forward(entry.name, value) }
        case .literal(let literal):
            forward(entry.name, literal)
        case nil:
            continue
        }
    }
    for entry in keychain {
        guard acceptable(entry.name, entry.value), stagedNames.insert(entry.name).inserted else { continue }
        guest.removeAll { $0.0 == entry.name }
        guest.append((entry.name, entry.value))
    }
    if let port = egressProxyPort, (1...65535).contains(port) {
        let proxy = egressProxyURL(port: port, credential: egressProxyCredential)
        for name in ["HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy"] {
            guest.append((name, proxy))
        }
        guest.append(("NO_PROXY", "localhost,127.0.0.1,::1"))
        guest.append(("no_proxy", "localhost,127.0.0.1,::1"))
    }
    var environment = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
    if let home = hostEnvironment["HOME"], home.hasPrefix("/"), home.contains("\0") == false {
        environment.append("HOME=\(home)")
    }
    // rv-microvm hands COLORTERM to a terminal run (BoxTerminalEnvironment);
    // without it the guest agent draws in 256 colours. Only the two
    // values the guest accepts travel. TERM stays behind on purpose: the
    // guest may lack the Mac terminal's terminfo, so it keeps its fallback.
    if let colorTerm = hostEnvironment["COLORTERM"], colorTerm == "truecolor" || colorTerm == "24bit" {
        environment.append("COLORTERM=\(colorTerm)")
    }
    environment += guest.map { "\(microVMForwardedPrefix)\($0.0)=\($0.1)" }
    return MicroVMRuntimeEnvironment(environment: environment, forwardedNames: guest.map(\.0))
}
#endif
