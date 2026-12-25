/// What an agent in the lighter box finds of this computer's tools: the
/// `PATH` it gets, and what it may read and run. It writes none of it.
///
/// Landlock only grants. Where a tool's folder has a secret in it (a
/// registry token in `~/.cargo`), its other names are granted one by one.
struct AgentCageTools: Equatable, Sendable {
    struct Place: Equatable, Sendable {
        /// The person's home.
        var home: String
        /// The project, which the box has a copy of and never reads itself.
        var project: String
        var copy: String
        /// rv's own folder.
        var configuration: String
    }

    var path: String
    /// Real paths, none inside another.
    var readable: [String]

    /// Where Linux tools keep themselves in a home, beside the folders
    /// `ContainedToolchainRoots` knows.
    static let homeRoots = [
        ".local/lib", ".local/share/mise", ".local/share/fnm", ".local/share/pnpm", ".local/share/uv", ".opencode",
    ]
    /// Beside a tool's folder, everyone's: never granted whole.
    static let shared = [".local", ".local/share", ".local/state", ".config", ".cache"]
    static let systemRoots = ["/home/linuxbrew/.linuxbrew"]
    /// A folder with more names than this is not granted name by name.
    static let mostNames = 1_024

    static func find(
        hostPATH: String?, executable: String, place: Place, probe: ContainedPATHProbe = .live
    ) -> AgentCageTools {
        let entries = (hostPATH ?? "").split(separator: ":").map { inBox(String($0), place, probe) }
        let sanitized = ContainedPATH.sanitize(
            hostPATH: entries.joined(separator: ":"), hostHome: place.home, agentBin: nil, probe: probe)
        var wanted = sanitized.directories + sanitized.impliedDirectories
        wanted += ContainedToolchainRoots.existingHomeStateRoots(hostHome: place.home, probe: probe)
        wanted += homeRoots.map { "\(place.home)/\($0)" }.filter(probe.isDirectory)
        wanted += systemRoots.filter(probe.isDirectory)
        wanted += program(executable, onPath: sanitized.directories, probe)

        var secrets = ContainedSensitivePaths.denyPaths(hostHome: place.home, excluding: [])
        secrets += sanitized.sensitiveFiles + [place.configuration, place.project]
        secrets += secrets.compactMap(probe.realpath)
        let shared = Set(shared.map { "\(place.home)/\($0)" })
        return AgentCageTools(
            path: sanitized.value,
            readable: outermost(wanted.compactMap(probe.realpath)
                .filter { holds($0, place.home) == false && shared.contains($0) == false }
                .flatMap { around($0, secrets: Array(Set(secrets)), probe) }))
    }

    /// `path`, in the copy when it is the project or in it.
    static func inBox(_ path: String, _ place: Place, _ probe: ContainedPATHProbe = .live) -> String {
        for spelling in [path, probe.realpath(path) ?? path]
        where spelling == place.project || spelling.hasPrefix(place.project + "/") {
            return place.copy + spelling.dropFirst(place.project.count)
        }
        return path
    }

    /// The program itself, and where it is installed when it was found on
    /// the `PATH`: an agent there is often a link to a versioned folder.
    private static func program(
        _ executable: String, onPath directories: [String], _ probe: ContainedPATHProbe
    ) -> [String] {
        guard let real = probe.realpath(executable) else { return [] }
        let named = probe.realpath(parent(executable))
        guard named.map(directories.contains) == true else { return [real] }
        let folder = parent(real)
        return [real, folder.hasSuffix("/bin") ? parent(folder) : folder]
    }

    /// `root`, or what it holds other than `secrets`. A link in a folder that
    /// is granted by name is left out: the helper would follow it.
    static func around(_ root: String, secrets: [String], _ probe: ContainedPATHProbe, depth: Int = 0) -> [String] {
        if secrets.contains(where: { root == $0 || root.hasPrefix($0 + "/") }) { return [] }
        let inside = secrets.filter { $0.hasPrefix(root + "/") }
        guard inside.isEmpty == false else { return [root] }
        guard depth < 16, let names = probe.listDirectory(root), names.count <= mostNames else { return [] }
        return names.flatMap { name -> [String] in
            let path = root + "/" + name
            guard probe.realpath(path) == path else { return [] }
            return around(path, secrets: inside, probe, depth: depth + 1)
        }
    }

    private static func outermost(_ paths: [String]) -> [String] {
        var kept: [String] = []
        for path in Set(paths).sorted(by: { ($0.utf8.count, $0) < ($1.utf8.count, $1) })
        where kept.contains(where: { path.hasPrefix($0 + "/") }) == false
            && LinuxAgentCage.systemReadRoots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) == false {
            kept.append(path)
        }
        return kept.sorted()
    }

    private static func holds(_ path: String, _ inner: String) -> Bool {
        path == "/" || path == inner || inner.hasPrefix(path + "/")
    }

    private static func parent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }
}
