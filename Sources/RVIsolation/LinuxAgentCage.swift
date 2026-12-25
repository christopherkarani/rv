/// The agent cage: the Linux box on a machine without KVM (plan piece
/// 8.3). It is the MCP server cage (`rv-isolation-exec --confine`,
/// docs/security/mcp-linux-sandbox.md) with an agent's profile:
///
///   reads     the system (`systemReadRoots`) and what the caller adds
///             (an agent install, a toolchain); never the user's home
///   writes    the project's private copy and the agent's own home
///             (`$TMPDIR` is inside it), nothing else. Shared scratch
///             (`/tmp`, `/dev/shm`) is opt-in: what other programs keep
///             there (a Kerberos ticket cache in `/tmp`) would be the
///             agent's to read
///   devices   `/dev/null` and friends; with terminals, `/dev/ptmx` and
///             `/dev/tty` carry `ioctl` (`--device`), so a build or a test
///             can open a terminal on Linux 6.10+. Of the terminals in
///             `/dev/pts` only the agent's own and the ones it makes are
///             its to open: who opens another reads what is typed in it
///   network   rv's own ports on loopback (its proxy, and a box's
///             gateway), connected by the connector outside the cage;
///             with `loopbackListen` the cage may also listen on
///             loopback and reach what it listens on (`--listen
///             loopback`), and nothing else
///   end       a box's (`box`) is over only when no program it started
///             is left, which the helper says on the pipe rv gave it
///
/// Pure: `arguments` is the helper's argv and `environment` the agent's
/// environment. `LinuxAgentCageLaunch` (Linux only) carries it out.
public struct LinuxAgentCage: Equatable, Sendable {
    /// What every agent may read and run. Missing ones are skipped by
    /// the helper. `/proc` is safe to read: Landlock keeps a caged
    /// process from the ptrace checks that guard other processes'
    /// `/proc/<pid>/environ` and memory.
    public static let systemReadRoots = [
        "/usr", "/bin", "/sbin", "/lib", "/lib32", "/lib64", "/libx32", "/etc", "/opt", "/nix/store",
        "/proc", "/sys",
    ]
    /// Device files any program writes to. No `ioctl` on them.
    public static let plainDevices = ["/dev/null", "/dev/zero", "/dev/full", "/dev/random", "/dev/urandom"]
    /// What a new terminal needs. These alone carry `ioctl`. Where the
    /// first is a link, it is one to the second. Never `/dev/pts` itself:
    /// the owner's other terminals are in it.
    public static let terminalDevices = ["/dev/ptmx", "/dev/pts/ptmx", "/dev/tty"]
    /// Scratch shared with other programs, for a caller that opts in: a
    /// socket another program made there is not the agent's to reach
    /// (`--temp`), but its files are. None by default.
    public static let sharedScratchRoots = ["/tmp", "/dev/shm"]
    /// The lowest Landlock ABI the cage runs under: TCP rules.
    public static let floorABI = 4

    public enum Refusal: Error, Equatable, Sendable, CustomStringConvertible {
        /// `"\(error)"` prints `reason`, never the case name.
        public var description: String { reason }

        case notAbsolute(String)
        /// A writable root that is `/`, holds a protected path, is one, or
        /// sits inside one; or a readable root that would expose one.
        case exposes(path: String, protected: String)
        /// The dynamic loader would act on it in rv's helper, before the cage.
        case loaderVariable(String)
        /// The helper's connector takes this many ports of rv's, and no more.
        case tooManyPorts(Int)

        public var reason: String {
            switch self {
            case .notAbsolute(let path):
                "\(path) is not an absolute, normalized path"
            case .exposes(let path, let protected):
                "\(path) would expose \(protected), which the box keeps out of reach"
            case .loaderVariable(let name):
                "its environment sets \(name), which the dynamic loader would act on before the box applies"
            case .tooManyPorts(let count):
                "it needs \(count) of rv's ports, and a box reaches \(LinuxAgentCage.maxPorts)"
            }
        }
    }

    /// The project's private copy (a worktree or copy, never the original).
    public var project: String
    /// The agent's own `$HOME`, outside the project.
    public var agentHome: String
    /// More read-only roots: the agent's install, toolchains.
    public var extraReadable: [String] = []
    /// More folders it writes: a sign-in that boxes share, what the owner's
    /// profile names.
    public var extraWritable: [String] = []
    public var sharedScratch: [String] = []
    /// rv's proxy on loopback: the one place the agent opens a TCP
    /// connection to off the machine.
    public var proxyPort: UInt16
    /// rv's other ports on loopback that the agent reaches.
    public var relayPorts: [UInt16] = []
    public var terminals: Bool = true
    public var loopbackListen: Bool = true
    /// What the helper writes on descriptor 3 once the cage is in force, and
    /// again when nothing the agent started is left (`--box`). Nil for a
    /// caller that keeps no such pipe.
    public var box: String?

    /// As many as the connector takes (`RV_CONFINE_PORTS`).
    public static let maxPorts = 4

    /// rv's ports, each once, the proxy's first.
    var ports: [UInt16] {
        var found: [UInt16] = []
        for port in [proxyPort] + relayPorts where found.contains(port) == false { found.append(port) }
        return found
    }

    /// Where the agent's `$TMPDIR` is: inside its own home.
    public var temporaryDirectory: String { agentHome + "/tmp" }

    /// Checks the roots against `protected` (absolute, normalized paths
    /// the box must keep out of reach: rv's configuration, credential
    /// stores). Landlock only grants, so a root may not hold a protected
    /// path or sit inside one.
    ///
    /// `home`, the person's own, is no root and no part of one; a tool
    /// installed inside it may be read. `ownFolders` are the box's own
    /// inside a protected folder: only what the agent writes is there.
    public func validate(
        protecting protected: Set<String>, home: String? = nil, ownFolders: [String] = []
    ) -> Refusal? {
        guard ports.count <= Self.maxPorts else { return .tooManyPorts(ports.count) }
        let writable = [project, agentHome] + extraWritable + sharedScratch
        for path in writable + extraReadable where Self.isNormalizedAbsolute(path) == false {
            return .notAbsolute(path)
        }
        for path in writable + extraReadable + Self.systemReadRoots {
            if path == "/" { return .exposes(path: path, protected: "/") }
            if let home, home == path || home.hasPrefix(path + "/") { return .exposes(path: path, protected: home) }
        }
        for path in extraReadable + Self.systemReadRoots {
            for guarded in protected.sorted() where Self.overlaps(path, guarded) {
                return .exposes(path: path, protected: guarded)
            }
        }
        for path in writable {
            let own = ownFolders.contains { path == $0 || path.hasPrefix($0 + "/") }
            for guarded in protected.sorted() where Self.overlaps(path, guarded) {
                if own, path.hasPrefix(guarded + "/") { continue }
                return .exposes(path: path, protected: guarded)
            }
        }
        return nil
    }

    private static func overlaps(_ path: String, _ guarded: String) -> Bool {
        guarded == path || guarded.hasPrefix(path + "/") || path.hasPrefix(guarded + "/")
    }

    /// `rv-isolation-exec`'s arguments: the floor ABI, the roots, the
    /// connector's ports, then the agent's executable and its whole argv
    /// (`argv[0]` included).
    public func arguments(executable: String, argv: [String]) -> [String] {
        var arguments = ["--confine", String(Self.floorABI)]
        arguments += (Self.systemReadRoots + extraReadable).flatMap { ["--read", $0] }
        arguments += ([project, agentHome] + extraWritable).flatMap { ["--write", $0] }
        arguments += Self.plainDevices.flatMap { ["--write", $0] }
        arguments += sharedScratch.flatMap { ["--temp", $0] }
        if terminals {
            arguments += Self.terminalDevices.flatMap { ["--device", $0] }
            arguments += ["--terminal", "own"]
        }
        arguments += ports.flatMap { ["--tcp", String($0)] }
        if loopbackListen {
            arguments += ["--listen", "loopback"]
        }
        if let box { arguments += ["--box", box] }
        return arguments + ["--", executable] + argv
    }

    /// The agent's environment from `base`: its own home and scratch,
    /// the proxy for every client that reads the usual variables, and
    /// loopback left direct (the connector carries it). Fails on a
    /// variable the loader would act on in the helper.
    public func environment(base: [String: String], proxyURL: String) -> Result<[String: String], Refusal> {
        if let name = base.keys.sorted().first(where: Self.isLoaderVariable) {
            return .failure(.loaderVariable(name))
        }
        var environment = base
        environment["HOME"] = agentHome
        environment["TMPDIR"] = temporaryDirectory
        for name in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"] {
            environment[name] = proxyURL
        }
        let direct = loopbackListen ? "localhost,127.0.0.1,::1" : ""
        environment["NO_PROXY"] = direct
        environment["no_proxy"] = direct
        return .success(environment)
    }

    public static func isLoaderVariable(_ name: String) -> Bool {
        name.hasPrefix("LD_") || name == "GLIBC_TUNABLES"
    }

    static func isNormalizedAbsolute(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        if path == "/" { return true }
        guard path.hasSuffix("/") == false else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            .allSatisfy { $0.isEmpty == false && $0 != "." && $0 != ".." }
    }
}
