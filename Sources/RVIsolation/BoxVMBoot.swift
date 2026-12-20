import Foundation
/// How a runner boots and shares one project's VM (plan pieces 1.3, 1.4,
/// 1.5, 1.6, 1.9): the validated box request, the boot plan (disks, shares,
/// the guest init plan, relays), the warm holder's bookkeeping, the attach
/// wire between `rv-microvm run` and the process that holds the VM, and the
/// terminal pieces (detach keys, TERM).
///
/// Compiled into two modules like `BoxProjectVM.swift`:
/// `Packages/rv-microvm/Sources/RVMicroVMCore/BoxVMBoot.swift` is a symlink
/// to this file. Keep it pure: no imports, no I/O, no clock reads.

// MARK: - The request (`rv-microvm run --box-*`)

/// A boxed agent run: the project to copy into the VM, the VM's name, and
/// the seat the agent takes. Absent flags mean a classic one-shot run.
package struct BoxRunRequest: Equatable, Sendable {
    /// The canonical project path. The guest sees its private copy here.
    package let project: String
    package let id: BoxProjectID
    /// Launcher name (`claude`, `codex`, `agy`, `shell`, ...).
    package let agent: String
    /// Mac-to-box ports: the Mac's 127.0.0.1:<port> reaches the guest's.
    package let publishPorts: [Int]
    /// The launch's folder under ``BoxProjectVMLayout/homeStage`` (a
    /// ``BoxHomeStage`` token): the guest home takes its files at start.
    package let homeStage: String?

    package enum Refusal: Error, Equatable, Sendable, CustomStringConvertible {
        /// Some but not all of --box-project, --box-id, --box-agent.
        case incomplete
        case projectNotAbsolute(String)
        case invalidID(String)
        case invalidAgent(String)
        case invalidPublishPort(Int)
        case duplicatePublishPort(Int)
        case publishWithoutBox
        case invalidHomeStage(String)

        package var description: String {
            switch self {
            case .incomplete: "--box-project, --box-id and --box-agent must be given together"
            case .projectNotAbsolute(let path): "--box-project must be an absolute path other than /: \(path)"
            case .invalidID(let id): "--box-id must be 16...64 lowercase hex digits: \(id)"
            case .invalidAgent(let name): "--box-agent must be 1...32 of a-z, 0-9, - and _: \(name)"
            case .invalidPublishPort(let port): "--publish-port \(port) is out of range 1...65535"
            case .duplicatePublishPort(let port): "--publish-port \(port) is given twice"
            case .publishWithoutBox: "--publish-port needs a box run (--box-project)"
            case .invalidHomeStage(let token): "--box-home-stage must be 16...64 lowercase hex digits: \(token)"
            }
        }
    }

    package init(project: String, id: BoxProjectID, agent: String, publishPorts: [Int], homeStage: String? = nil) {
        self.project = project
        self.id = id
        self.agent = agent
        self.publishPorts = publishPorts
        self.homeStage = homeStage
    }

    /// Nil when no box flag is given.
    package static func validate(
        project: String?, id: String?, agent: String?, publishPorts: [Int], homeStage: String? = nil
    ) -> Result<BoxRunRequest?, Refusal> {
        guard project != nil || id != nil || agent != nil else {
            if homeStage != nil { return .failure(.incomplete) }
            return publishPorts.isEmpty ? .success(nil) : .failure(.publishWithoutBox)
        }
        guard let project, let id, let agent else { return .failure(.incomplete) }
        guard project.hasPrefix("/"), project != "/" else { return .failure(.projectNotAbsolute(project)) }
        guard let projectID = BoxProjectID(id) else { return .failure(.invalidID(id)) }
        guard BoxAgentSeat.isAgentName(agent) else { return .failure(.invalidAgent(agent)) }
        var seen = Set<Int>()
        for port in publishPorts {
            guard BoxPortGrants.isPort(port) else { return .failure(.invalidPublishPort(port)) }
            guard seen.insert(port).inserted else { return .failure(.duplicatePublishPort(port)) }
        }
        if let homeStage, BoxHomeStage.isToken(homeStage) == false { return .failure(.invalidHomeStage(homeStage)) }
        return .success(BoxRunRequest(
            project: project, id: projectID, agent: agent, publishPorts: publishPorts, homeStage: homeStage))
    }
}

extension BoxAgentSeat {
    /// Launcher names: 1...32 of `a-z`, `0-9`, `-`, `_`.
    package static func isAgentName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 32
            && name.utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 95 }
    }
}

// MARK: - What the VM keeps between boots

/// The host's record of one project's VM (`vm.json` in its layout).
package struct BoxVMRecord: Codable, Equatable, Sendable {
    package var schema: Int = 1
    /// The first copy of the project finished (rv-box-init exited 0 after
    /// its seed step). The guest also keeps its own marker on the disk.
    package var seeded: Bool = false
    /// The image reference the VM last booted.
    package var image: String?
    /// The owner's answers about box-to-Mac ports (asked once per port).
    package var allowedPorts: [Int] = []
    package var refusedPorts: [Int] = []
    /// The owner's answers about box ports opened on the Mac (asked once
    /// per port, ``BoxPortWatch``). Optional so a record from before them
    /// still decodes (a record that fails to decode would seed again).
    package var forwardAllowed: [Int]?
    package var forwardRefused: [Int]?

    package init(seeded: Bool = false, image: String? = nil, allowedPorts: [Int] = [], refusedPorts: [Int] = []) {
        self.seeded = seeded
        self.image = image
        self.allowedPorts = allowedPorts
        self.refusedPorts = refusedPorts
    }

    package var grants: BoxPortGrants {
        BoxPortGrants(allowed: Set(allowedPorts), refused: Set(refusedPorts))
    }

    /// Whether this boot may skip the seed: the record says so and the
    /// project disk is still there. A lost disk is seeded again.
    package func skipsSeed(projectDiskExists: Bool) -> Bool { seeded && projectDiskExists }
}

// MARK: - The boot plan

/// One persistent disk of a project's VM.
package struct BoxDisk: Equatable, Sendable {
    package enum Role: String, Equatable, Sendable {
        case project, home, build
    }

    package let role: Role
    package let hostPath: String
    /// Size of a disk created now (sparse); an existing disk keeps its size.
    package let bytes: UInt64
    /// Where the runtime mounts it in the guest.
    package let guestMount: String
    /// The block device it appears as.
    package let guestDevice: String
}

/// Everything a runner needs to boot one project's VM.
package struct BoxVMBootPlan: Equatable, Sendable {
    /// In attach order (``BoxGuestDevices``).
    package let disks: [BoxDisk]
    /// rv's masked copy of the project folder, shared read-only at
    /// ``BoxGuestPlan/sourceShare`` for the seed or the refresh of this
    /// boot (``BoxGuestPlan/needsSourceShare(seeded:)``).
    package let sourceShare: String?
    /// Host directory holding the plan file, shared read-only at
    /// ``BoxVMBoot/guestBootDirectory``.
    package let bootDirectory: String
    /// Contents of `<bootDirectory>/plan`.
    package let planText: String
    /// ``BoxProjectVMLayout/homeStage``, shared read-only at
    /// ``BoxHomeStage/guestDirectory`` for the whole boot: each launch adds
    /// its own folder there and the guest home takes it at agent start.
    package let homeStageShare: String
    /// ``BoxClaudeLogin/hostFolder(stateRoot:)``, shared read-write at
    /// ``BoxClaudeLogin/guestDirectory``: where Claude Code keeps its own
    /// login, one for every box on this Mac.
    package let claudeLoginShare: String
    /// The guest init run as root before any agent.
    package let initArguments: [String]
    /// Host loopback ports the guest reaches at its own 127.0.0.1: rv's
    /// proxy and gateway first, then Mac ports the owner said yes to.
    package let relayPorts: [Int]
    /// Guest loopback ports the Mac reaches at its own 127.0.0.1.
    package let publishPorts: [Int]
    package let home: String
    package let user: String
}

package enum BoxVMBoot {
    /// Where the plan directory appears in the guest. Under `/run/rv`, which
    /// ``BoxGuestPlan`` reserves.
    package static let guestBootDirectory = "/run/rv/box"
    package static let planFileName = "plan"
    /// Installed by the agent image's Containerfile.
    package static let initPath = "/usr/local/sbin/rv-box-init"

    package enum Refusal: Error, Equatable, Sendable, CustomStringConvertible {
        case guestPlan(BoxGuestPlan.Refusal)
        case relay(BoxRelayPlan.Refusal)
        /// A Mac-to-box port that rv relays the other way already.
        case publishPortTaken(Int)
        /// Relayed plus published ports exceed what the guest relay carries.
        case tooManyPorts(Int)
        case layoutMismatch
        case userUnusable(String)

        package var description: String {
            switch self {
            case .guestPlan(.projectPathNotAbsolute): "the project path is not absolute"
            case .guestPlan(.projectPathUnusable): "the project path has characters or segments the box cannot use"
            case .guestPlan(.homeNotAbsolute): "the image's home is not an absolute path"
            case .guestPlan(.projectPathReserved): "the project path overlaps a path the box needs (/rv, /run, /etc, home, ...)"
            case .relay(.invalidServicePort(let port)): "rv service port \(port) is out of range"
            case .relay(.tooManyPorts(let count)): "\(count) relayed ports exceed the limit of \(BoxRelayPlan.maxPorts)"
            case .publishPortTaken(let port): "port \(port) is already relayed from the Mac into the box"
            case .tooManyPorts(let count): "\(count) relayed and published ports exceed the limit of \(BoxRelayPlan.maxPorts)"
            case .layoutMismatch: "the VM layout belongs to another project"
            case .userUnusable(let user): "the image's user \(user) is not a plain user name"
            }
        }
    }

    /// The plan for one boot. `seeded` comes from
    /// ``BoxVMRecord/skipsSeed(projectDiskExists:)``; `treeBytes` sizes a
    /// project disk that does not exist yet.
    package static func plan(
        request: BoxRunRequest,
        layout: BoxProjectVMLayout,
        home: String,
        user: String,
        seeded: Bool,
        treeBytes: UInt64,
        servicePorts: [Int],
        grants: BoxPortGrants,
        devices: BoxGuestDevices = .containerization
    ) -> Result<BoxVMBootPlan, Refusal> {
        guard layout.project == request.id else { return .failure(.layoutMismatch) }
        guard BoxAgentSeat.isAgentName(user) else { return .failure(.userUnusable(user)) }
        let steps: [BoxGuestStep]
        switch BoxGuestPlan.steps(projectPath: request.project, home: home, seeded: seeded, devices: devices) {
        case .failure(let refusal): return .failure(.guestPlan(refusal))
        case .success(let value): steps = value
        }
        let relayPorts: [Int]
        switch BoxRelayPlan.ports(services: servicePorts, grants: grants) {
        case .failure(let refusal): return .failure(.relay(refusal))
        case .success(let value): relayPorts = value
        }
        let reserved = Set(relayPorts)
        for port in request.publishPorts where grants.decide(port, .macToBox, reserved: reserved) != .open {
            return .failure(.publishPortTaken(port))
        }
        let total = relayPorts.count + request.publishPorts.count
        guard total <= BoxRelayPlan.maxPorts else { return .failure(.tooManyPorts(total)) }
        let disks = [
            BoxDisk(
                role: .project, hostPath: layout.projectDisk,
                bytes: BoxDiskSizing.projectDiskBytes(treeBytes: treeBytes),
                guestMount: BoxGuestPlan.projectDiskMount, guestDevice: devices.project),
            BoxDisk(
                role: .home, hostPath: layout.homeDisk, bytes: BoxDiskSizing.homeDiskBytes,
                guestMount: home, guestDevice: devices.home),
            BoxDisk(
                role: .build, hostPath: layout.buildDisk, bytes: BoxDiskSizing.buildDiskBytes,
                guestMount: BoxGuestPlan.buildMount, guestDevice: devices.build),
        ]
        return .success(BoxVMBootPlan(
            disks: disks,
            sourceShare: BoxGuestPlan.needsSourceShare(seeded: seeded) ? request.project : nil,
            bootDirectory: "\(layout.directory)/boot",
            planText: BoxGuestPlan.render(steps),
            homeStageShare: layout.homeStage,
            claudeLoginShare: BoxClaudeLogin.hostFolder(stateRoot: layout.stateRoot),
            initArguments: [initPath, "\(guestBootDirectory)/\(planFileName)"],
            relayPorts: relayPorts,
            publishPorts: request.publishPorts,
            home: home,
            user: user
        ))
    }
}

// MARK: - Claude's own login

/// Where Claude Code keeps its subscription login in a box. Claude signs
/// itself in inside the box (`/login`, Anthropic's own flow) and writes
/// its login file to this folder; rv never reads, keeps or swaps it.
/// Anthropic's terms bar developers from collecting, storing or
/// intermediating Claude.ai credentials, and allow an end user signing in
/// to the unmodified Claude Code binary where a platform hosts it.
///
/// One folder for every box on the Mac, so a second project starts signed
/// in. `CLAUDE_SECURESTORAGE_CONFIG_DIR` moves only Claude's login file
/// there; its settings, history and memory stay in each box's own home.
/// Should Claude stop reading that variable, it keeps the login in the
/// box's home disk instead: one sign-in per project, nothing worse.
package enum BoxClaudeLogin {
    /// Read by Claude Code: the folder for its login file alone.
    package static let storageVariable = "CLAUDE_SECURESTORAGE_CONFIG_DIR"
    /// Under `/rv`, which ``BoxGuestPlan`` reserves.
    package static let guestDirectory = "/rv/claude-login"
    /// The file Claude writes there. rv only checks that it exists and
    /// deletes it on sign-out, never opening it.
    package static let fileName = ".credentials.json"

    /// The owner-only host folder under the micro-VM state root.
    package static func hostFolder(stateRoot: String) -> String {
        var root = stateRoot
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        return "\(root)/claude-login"
    }

    /// Set on every session of a box booted with the share.
    package static var environment: [String] { ["\(storageVariable)=\(guestDirectory)"] }

    /// `entries` with rv's value for ``storageVariable`` in place of any other.
    package static func applied(to entries: [String]) -> [String] {
        entries.filter { $0.hasPrefix(storageVariable + "=") == false } + environment
    }
}

// MARK: - Box home files (3.5 in the VM)

/// How rv's box home files reach the guest home disk. Per launch, the host
/// stages the files `BoxAgentLaunchPlan` chose (settings, the login's
/// stand-in such as Codex's `auth.json`, git) into
/// `<homeStage>/<token>/owned` and `.../copied`; the warm VM sees that
/// folder read-only, and before the agent starts `rv-box-init --home`
/// copies it into the home **as the guest user** (never root, so a link
/// the agent planted can only redirect its own writes), with no link
/// followed in the home:
/// - `owned`: rv-managed stand-ins and routing, replaced every launch (a
///   stale placeholder never works); an entry that is not a regular file
///   is left alone.
/// - `copied`: the user's own settings, written only when the home has no
///   entry by that name, so what the agent changed in the box wins.
package enum BoxHomeStage {
    package static let guestDirectory = "/run/rv/home-stage"
    package static let ownedFolder = "owned"
    package static let copiedFolder = "copied"

    /// 16...64 lowercase hex digits, safe as one folder name.
    package static func isToken(_ token: String) -> Bool {
        (16...64).contains(token.utf8.count)
            && token.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    /// Guest argv, run as the image's user, that copies launch `token`'s
    /// files into `home`. Nil for a token that is not one.
    package static func guestArguments(token: String, home: String) -> [String]? {
        guard isToken(token), home.hasPrefix("/") else { return nil }
        return [BoxVMBoot.initPath, "--home", "\(guestDirectory)/\(token)", home]
    }

    /// Guest argv, run as the image's user before ``guestArguments``, that
    /// undoes what a box stopped before its disks were flushed left behind:
    /// files with their length but only zero bytes (or none). A copied
    /// file that is damaged while rv's staged copy is not goes, so the copy
    /// writes it again (the damaged manifest no longer vouches for it), and
    /// so do a damaged manifest and OpenCode's `service.json`, which
    /// OpenCode refuses to start over. Nothing behind a link is touched.
    package static func repairArguments(token: String, home: String) -> [String]? {
        guard isToken(token), home.hasPrefix("/") else { return nil }
        return ["/bin/sh", "-c", repairScript, "rv-home-repair", "\(guestDirectory)/\(token)", home]
    }

    /// `$1` the stage, `$2` the home. See ``repairArguments(token:home:)``.
    package static let repairScript = #"""
        stage=$1 home=$2
        damaged() {
            [ -f "$1" ] && [ ! -L "$1" ] && [ "$(tr -d '\000' < "$1" | head -c 1 | wc -c | tr -d ' ')" = 0 ]
        }
        unlinked() {
            parent=$(dirname "$1")
            [ "$(cd "$parent" 2>/dev/null && pwd -P)" = "$parent" ]
        }
        drop() {
            if damaged "$1" && unlinked "$1"; then rm -f "$1"; fi
        }
        if [ -d "$stage/copied" ] && cd "$stage/copied"; then
            find . -type f | while IFS= read -r relative; do
                relative=${relative#./}
                case "/$relative/" in */../*|*/./*|//) continue ;; esac
                [ -s "$relative" ] && ! damaged "$relative" || continue
                drop "$home/$relative"
            done
        fi
        drop "$home/.cache/rv/home-manifest"
        drop "$home/.config/opencode/service.json"
        exit 0
        """#

    /// Whether a home-relative path can travel to the guest copy, which
    /// reads one path per line: no control characters, no `.`/`..`.
    package static func isStageablePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && path.utf8.count <= 1024
            && path.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f }
            && path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

// MARK: - Egress (1.4)

/// The guest has no network card; it leaves only through relayed host
/// loopback ports. A proxy variable naming anything else would only make
/// every request fail, so the runner refuses it with one line instead.
package enum BoxEgressCheck {
    package static let proxyNames: Set<String> = [
        "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "all_proxy",
    ]

    /// Nil when every proxy variable points at guest loopback on a relayed
    /// port, else the line to print.
    package static func refusal(environment: [String], relayPorts: [Int]) -> String? {
        for entry in environment {
            guard let equals = entry.firstIndex(of: "=") else { continue }
            let name = String(entry[..<equals])
            guard proxyNames.contains(name) else { continue }
            let value = String(entry[entry.index(after: equals)...])
            guard let port = loopbackPort(value), relayPorts.contains(port) else {
                return "\(name) must name rv's proxy on a relayed loopback port; the box has no other way out"
            }
        }
        return nil
    }

    /// The port of `scheme://[userinfo@]host:port[/...]` when host is
    /// loopback, else nil.
    package static func loopbackPort(_ value: String) -> Int? {
        guard let schemeEnd = value.range(of: "://") else { return nil }
        let scheme = value[..<schemeEnd.lowerBound].lowercased()
        guard ["http", "https", "socks5", "socks5h"].contains(scheme) else { return nil }
        var authority = value[schemeEnd.upperBound...]
        if let slash = authority.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            authority = authority[..<slash]
        }
        if let at = authority.lastIndex(of: "@") { authority = authority[authority.index(after: at)...] }
        guard let colon = authority.lastIndex(of: ":") else { return nil }
        let host = authority[..<colon].lowercased()
        let portText = authority[authority.index(after: colon)...]
        guard ["127.0.0.1", "localhost", "[::1]"].contains(host),
            !portText.isEmpty, portText.count <= 5, portText.allSatisfy({ $0.isASCII && $0.isNumber }),
            let port = Int(portText), BoxPortGrants.isPort(port)
        else { return nil }
        return port
    }
}

// MARK: - Terminal (1.5)

/// TERM and COLORTERM for a terminal launch: the Mac terminal's own values
/// when they are plain names, so colors and keys match what the owner sees.
package enum BoxTerminalEnvironment {
    package static let fallbackTerm = "xterm-256color"

    package static func entries(term: String?, colorTerm: String?) -> [(name: String, value: String)] {
        let chosen = term.flatMap { isPlainName($0) ? $0 : nil } ?? fallbackTerm
        var out: [(name: String, value: String)] = [("TERM", chosen)]
        if let colorTerm, colorTerm == "truecolor" || colorTerm == "24bit" {
            out.append(("COLORTERM", colorTerm))
        }
        return out
    }

    private static func isPlainName(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 64 else { return false }
        return value.utf8.allSatisfy {
            ($0 >= 97 && $0 <= 122) || ($0 >= 65 && $0 <= 90) || ($0 >= 48 && $0 <= 57)
                || $0 == 45 || $0 == 46 || $0 == 43 || $0 == 95
        }
    }
}

/// Detach keys for a terminal session: Ctrl-] then `d` leaves the agent
/// running in the warm VM; Ctrl-] Ctrl-] types one Ctrl-]; Ctrl-] then
/// anything else passes both bytes through. Feed it every stdin chunk.
package struct BoxDetachKeys: Equatable, Sendable {
    package static let prefix: UInt8 = 0x1d
    package static let detach: UInt8 = 0x64  // "d"
    package static let help = "Ctrl-] d"

    private var pendingPrefix = false
    /// A terminal report the agent asked for (a mouse move, a focus
    /// change) that arrived between Ctrl-] and d: it goes to the guest
    /// and the chord still counts, so a moving mouse never eats it.
    private var report: [UInt8] = []

    package init() {}

    /// The bytes to send to the guest and whether the owner asked to detach.
    /// Bytes after a detach in the same chunk are dropped.
    package mutating func feed(_ bytes: [UInt8]) -> (forward: [UInt8], detach: Bool) {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        for byte in bytes {
            if pendingPrefix, report.isEmpty == false || byte == 0x1b {
                report.append(byte)
                switch Self.reportState(report) {
                case .partial:
                    continue
                case .complete:
                    out += report
                    report = []
                    continue
                case .notAReport:
                    // Not a report: the prefix and these bytes are the
                    // owner's typing, in the order typed.
                    pendingPrefix = false
                    out.append(Self.prefix)
                    out += report
                    report = []
                    continue
                }
            }
            if pendingPrefix {
                pendingPrefix = false
                if byte == Self.detach { return (out, true) }
                if byte == Self.prefix {
                    out.append(Self.prefix)
                } else {
                    out.append(Self.prefix)
                    out.append(byte)
                }
            } else if byte == Self.prefix {
                pendingPrefix = true
            } else {
                out.append(byte)
            }
        }
        return (out, false)
    }

    enum ReportState: Equatable { case partial, complete, notAReport }

    /// SGR mouse (`ESC [ < b ; x ; y M|m`), X10 mouse (`ESC [ M` and three
    /// bytes) and focus (`ESC [ I|O`): what a terminal sends unasked while
    /// a full-screen agent tracks the mouse.
    static func reportState(_ bytes: [UInt8]) -> ReportState {
        guard bytes.count <= 32, bytes.first == 0x1b else { return .notAReport }
        guard bytes.count > 1 else { return .partial }
        guard bytes[1] == 0x5b else { return .notAReport }  // [
        guard bytes.count > 2 else { return .partial }
        switch bytes[2] {
        case 0x49, 0x4f:  // I, O
            return bytes.count == 3 ? .complete : .notAReport
        case 0x4d:  // M: three raw bytes follow
            return bytes.count < 6 ? .partial : (bytes.count == 6 ? .complete : .notAReport)
        case 0x3c:  // <
            for (index, byte) in bytes.enumerated().dropFirst(3) {
                if (0x30...0x39).contains(byte) || byte == 0x3b { continue }
                if (byte == 0x4d || byte == 0x6d), index == bytes.count - 1 { return .complete }
                return .notAReport
            }
            return .partial
        default:
            return .notAReport
        }
    }
}

/// The terminal modes a full-screen agent turned on, read from its output:
/// stepping away turns them off (the owner's shell is not left on the
/// agent's alternate screen), coming back turns them on again before the
/// agent repaints.
package struct BoxTerminalModes: Equatable, Sendable {
    /// Alternate screens, mouse reports, focus events and bracketed paste.
    package static let tracked: Set<Int> = [47, 1047, 1049, 1000, 1002, 1003, 1004, 1005, 1006, 1015, 2004]
    static let alternateScreens = [1049, 1047, 47]

    package private(set) var on: Set<Int> = []
    /// Keyboard protocol flags the agent pushed (`CSI > flags u`).
    package private(set) var keyboard: Int?
    private var pending: [UInt8] = []

    package init() {}

    package mutating func feed(_ bytes: [UInt8]) {
        for byte in bytes {
            if byte == 0x1b {
                pending = [byte]
                continue
            }
            guard pending.isEmpty == false else { continue }
            pending.append(byte)
            if pending.count == 2 {
                if byte != 0x5b { pending = [] }  // [
                continue
            }
            switch byte {
            case 0x20...0x3f where pending.count <= 64:
                continue
            case 0x40...0x7e:
                apply(pending)
                pending = []
            default:
                pending = []
            }
        }
    }

    private mutating func apply(_ sequence: [UInt8]) {
        guard sequence.count >= 4 else { return }
        let prefix = sequence[2]
        let final = sequence[sequence.count - 1]
        let body = sequence[3..<(sequence.count - 1)]
        guard body.allSatisfy({ (0x30...0x39).contains($0) || $0 == 0x3b }) else { return }
        let numbers = body.split(separator: 0x3b, omittingEmptySubsequences: false)
            .map { Int(String(decoding: $0, as: UTF8.self)) }
        switch (prefix, final) {
        case (0x3f, 0x68), (0x3f, 0x6c):  // ? h / ? l
            for case let mode? in numbers where Self.tracked.contains(mode) {
                if final == 0x68 { on.insert(mode) } else { on.remove(mode) }
            }
        case (0x3e, 0x75):  // > flags u
            let flags = numbers.first.flatMap { $0 } ?? 0
            keyboard = flags == 0 ? nil : flags
        case (0x3c, 0x75):  // < u
            keyboard = nil
        default:
            break
        }
    }

    /// Turns every tracked mode that is on off, the alternate screen last.
    package var leaving: [UInt8] {
        var text = keyboard == nil ? "" : "\u{1B}[<u"
        for mode in on.sorted() where Self.alternateScreens.contains(mode) == false {
            text += "\u{1B}[?\(mode)l"
        }
        for mode in Self.alternateScreens where on.contains(mode) {
            text += "\u{1B}[?\(mode)l"
        }
        return Array(text.utf8)
    }

    /// Turns them on again, the alternate screen first.
    package var restoring: [UInt8] {
        var text = ""
        for mode in Self.alternateScreens.reversed() where on.contains(mode) {
            text += "\u{1B}[?\(mode)h"
        }
        for mode in on.sorted() where Self.alternateScreens.contains(mode) == false {
            text += "\u{1B}[?\(mode)h"
        }
        if let keyboard { text += "\u{1B}[>\(keyboard)u" }
        return Array(text.utf8)
    }
}

/// What `rv-microvm run` writes when the owner steps away (Ctrl-] d). The
/// run then stays up, parked, so the agent keeps its rv services; rv's
/// terminal session reads this as "the agent keeps running" and gives the
/// shell back. A private OSC: a terminal that sees one ignores it.
package enum BoxSteppedAway {
    package static let marker = Array("\u{1B}]6973;rv-stepped-away\u{07}".utf8)

    /// Finds the marker in a stream of chunks; the bytes before a chunk
    /// already went out, so a marker split across two chunks is closed
    /// with BEL instead of taken out.
    package struct Scanner: Sendable {
        private var tail: [UInt8] = []

        package init() {}

        package mutating func feed(_ chunk: [UInt8]) -> (output: [UInt8], found: Bool) {
            let joined = tail + chunk
            guard let start = Self.find(BoxSteppedAway.marker, in: joined) else {
                tail = Array(joined.suffix(BoxSteppedAway.marker.count - 1))
                return (chunk, false)
            }
            tail = []
            let end = start + BoxSteppedAway.marker.count
            let inChunk = max(0, start - (joined.count - chunk.count))
            var output = Array(chunk[..<inChunk]) + Array(joined[end...])
            if start < joined.count - chunk.count { output.insert(0x07, at: 0) }
            return (output, true)
        }

        static func find(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
            guard haystack.count >= needle.count else { return nil }
            for index in 0...(haystack.count - needle.count) where haystack[index] == needle[0] {
                if Array(haystack[index..<(index + needle.count)]) == needle { return index }
            }
            return nil
        }
    }
}

// The warm holder (1.6) lives in BoxSharedSeat.swift, beside the seats it hands out.

/// Where the holder of a project's VM listens. Short and fixed, so a run
/// finds the holder without asking anyone: `/tmp/rvbox-<uid>/<id>.sock`.
/// The directory is the holder's, mode 0700, checked before use.
package enum BoxHolderPaths {
    package static func directory(uid: UInt32) -> String { "/tmp/rvbox-\(uid)" }

    package static func socket(uid: UInt32, project: BoxProjectID) -> String {
        "\(directory(uid: uid))/\(project.rawValue.prefix(32)).sock"
    }
}

// MARK: - Attach wire (run <-> holder)

/// What `rv-microvm run` sends the holder in its first frame. The run keeps
/// its own terminal: bytes travel as frames, so the holder never holds a
/// descriptor of the owner's terminal and a vanished run leaves nothing.
package struct BoxAttachRequest: Codable, Equatable, Sendable {
    package var schema: Int = 1
    package var project: String
    /// The agent image the run expects; a holder booted from another one
    /// refuses rather than run the agent on a stale image.
    package var image: String
    package var agent: String
    /// Guest argv; the executable is an absolute path in the image.
    package var command: [String]
    /// Forwarded guest values, `NAME=VALUE`, already resolved by the run.
    package var environment: [String]
    /// stdin is a terminal: run under a guest pty; detach keys apply.
    package var terminal: Bool
    /// TERM and COLORTERM for a terminal run, `NAME=VALUE`.
    package var terminalEnvironment: [String]
    /// rv's proxy and gateway ports on the Mac.
    package var relayPorts: [Int]
    package var publishPorts: [Int]
    /// The launch's ``BoxHomeStage`` token; nil when rv staged nothing.
    package var homeStage: String?
    /// rv's secret gateway port, one of `relayPorts`: gh in the box reaches
    /// it through ``BoxGitHubRelay``. Nil (an older rv, or no gateway): no
    /// gh socket in the guest.
    package var gatewayPort: Int?
    /// Schema 2 only: the ``BoxTurnVerb`` `rv undo` asks for. Nil for an agent run.
    package var turn: String?
    /// With ``turn`` only: the words of a ``BoxTurnCall`` after its verb
    /// (a span, a turn number, a path). Nil when the verb takes none.
    package var turnWords: [String]?

    package init(
        project: String, image: String, agent: String, command: [String], environment: [String], terminal: Bool,
        terminalEnvironment: [String] = [], relayPorts: [Int], publishPorts: [Int], homeStage: String? = nil,
        gatewayPort: Int? = nil
    ) {
        self.project = project
        self.image = image
        self.agent = agent
        self.command = command
        self.environment = environment
        self.terminal = terminal
        self.terminalEnvironment = terminalEnvironment
        self.relayPorts = relayPorts
        self.publishPorts = publishPorts
        self.homeStage = homeStage
        self.gatewayPort = gatewayPort
    }
}

/// One frame: a type byte, a 4-byte big-endian length, the payload.
package enum BoxAttachFrame: Equatable, Sendable {
    /// run -> holder, first frame: a JSON ``BoxAttachRequest``.
    case request([UInt8])
    /// holder -> run: the guest command is ready to start. The run writes
    /// its handshake, then answers ``proceed``: no guest activity precedes
    /// the handshake.
    case started
    /// run -> holder: the handshake is written; start the guest command.
    case proceed
    /// holder -> run: a detached session is back; buffered output follows.
    case reattached
    /// run -> holder: the terminal's size.
    case resize(columns: UInt16, rows: UInt16)
    /// run -> holder: deliver this signal to the guest command.
    case signal(Int32)
    /// holder -> run: the guest command exited with this status.
    case exit(Int32)
    /// run -> holder: the owner pressed the detach keys.
    case detach
    /// holder -> run: detached; the agent keeps running in the warm VM.
    case detached
    /// holder -> run: nothing ran; one UTF-8 line saying why.
    case refused([UInt8])
    /// holder -> run: a progress line to show (booting, first copy).
    case note([UInt8])
    /// run -> holder: bytes for the guest command's stdin.
    case stdin([UInt8])
    /// run -> holder: stdin reached end of file.
    case stdinClosed
    /// holder -> run: guest output.
    case stdout([UInt8])
    case stderr([UInt8])

    package static let maxPayload = 1 << 20

    private var tag: UInt8 {
        switch self {
        case .request: 1
        case .started: 2
        case .reattached: 3
        case .resize: 4
        case .signal: 5
        case .exit: 6
        case .detach: 7
        case .detached: 8
        case .refused: 9
        case .note: 10
        case .stdin: 11
        case .stdinClosed: 12
        case .stdout: 13
        case .stderr: 14
        case .proceed: 15
        }
    }

    package var encoded: [UInt8] {
        let payload: [UInt8]
        switch self {
        case .request(let bytes), .refused(let bytes), .note(let bytes), .stdin(let bytes), .stdout(let bytes),
            .stderr(let bytes):
            payload = bytes
        case .signal(let value), .exit(let value):
            payload = Self.bigEndian(UInt32(bitPattern: value))
        case .resize(let columns, let rows):
            payload = Self.bigEndian(UInt32(columns) << 16 | UInt32(rows))
        case .started, .proceed, .reattached, .detach, .detached, .stdinClosed:
            payload = []
        }
        return [tag] + Self.bigEndian(UInt32(payload.count)) + payload
    }

    /// Splits output bigger than one frame may carry.
    package static func chunked(_ bytes: [UInt8], _ make: ([UInt8]) -> BoxAttachFrame) -> [BoxAttachFrame] {
        guard !bytes.isEmpty else { return [] }
        return stride(from: 0, to: bytes.count, by: maxPayload).map {
            make(Array(bytes[$0..<min($0 + maxPayload, bytes.count)]))
        }
    }

    private static func bigEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
    }

    package enum DecodeError: Error, Equatable, Sendable {
        case unknownType(UInt8)
        case tooLarge(Int)
        case badLength(type: UInt8, length: Int)
    }

    /// Incremental decoder over a byte stream.
    package struct Decoder: Equatable, Sendable {
        private var buffer: [UInt8] = []
        private var start = 0

        package init() {}

        package mutating func feed(_ bytes: [UInt8]) {
            if start > 0, start == buffer.count {
                buffer.removeAll(keepingCapacity: true)
                start = 0
            }
            buffer += bytes
        }

        /// The next whole frame, nil when more bytes are needed.
        package mutating func next() -> Result<BoxAttachFrame?, DecodeError> {
            guard buffer.count - start >= 5 else { return .success(nil) }
            let type = buffer[start]
            let length = Int(buffer[start + 1]) << 24 | Int(buffer[start + 2]) << 16
                | Int(buffer[start + 3]) << 8 | Int(buffer[start + 4])
            guard length <= BoxAttachFrame.maxPayload else { return .failure(.tooLarge(length)) }
            guard buffer.count - start >= 5 + length else { return .success(nil) }
            let payload = Array(buffer[(start + 5)..<(start + 5 + length)])
            start += 5 + length
            if start > 1 << 16 {
                buffer.removeFirst(start)
                start = 0
            }
            var word: UInt32? {
                guard payload.count == 4 else { return nil }
                return UInt32(payload[0]) << 24 | UInt32(payload[1]) << 16 | UInt32(payload[2]) << 8
                    | UInt32(payload[3])
            }
            let frame: BoxAttachFrame?
            switch type {
            case 1: frame = .request(payload)
            case 2: frame = payload.isEmpty ? .started : nil
            case 3: frame = payload.isEmpty ? .reattached : nil
            case 4: frame = word.map { .resize(columns: UInt16($0 >> 16), rows: UInt16($0 & 0xffff)) }
            case 5: frame = word.map { .signal(Int32(bitPattern: $0)) }
            case 6: frame = word.map { .exit(Int32(bitPattern: $0)) }
            case 7: frame = payload.isEmpty ? .detach : nil
            case 8: frame = payload.isEmpty ? .detached : nil
            case 9: frame = .refused(payload)
            case 10: frame = .note(payload)
            case 11: frame = .stdin(payload)
            case 12: frame = payload.isEmpty ? .stdinClosed : nil
            case 13: frame = .stdout(payload)
            case 14: frame = .stderr(payload)
            case 15: frame = payload.isEmpty ? .proceed : nil
            default: return .failure(.unknownType(type))
            }
            guard let frame else { return .failure(.badLength(type: type, length: length)) }
            return .success(frame)
        }
    }
}

/// Output a detached session produced, kept for its reattach: the newest
/// `capacity` bytes. Enough to redraw a prompt; a TUI repaints on resize.
package struct BoxOutputBacklog: Equatable, Sendable {
    package static let defaultCapacity = 64 * 1024
    package let capacity: Int
    package private(set) var bytes: [UInt8] = []

    package init(capacity: Int = BoxOutputBacklog.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    package mutating func append(_ chunk: [UInt8]) {
        bytes += chunk
        if bytes.count > capacity { bytes.removeFirst(bytes.count - capacity) }
    }

    package mutating func drain() -> [UInt8] {
        defer { bytes = [] }
        return bytes
    }
}

// MARK: - Homecoming from the VM (1.8)

extension BoxProjectVMLayout {
    /// Where the holder leaves the guest project tree for rv to bring home
    /// (owner-only), and rv keeps what it last brought home.
    package var homecoming: String { "\(directory)/homecoming" }
    /// The guest tree as a GNU tar, written whole and renamed into place
    /// when an agent session ends.
    package var homecomingArchive: String { "\(homecoming)/tree.tar" }
    /// What the guest tree held at the last homecoming (or the first copy).
    package var homecomingBaseline: String { "\(homecoming)/baseline.json" }
    /// The box volume as rv's launch found it, recorded before every
    /// launch; the holder renames it over ``homecomingBaseline`` when that
    /// launch boots the VM, whose refresh then made the guest tree match
    /// it. A launch that finds the VM running leaves the baseline alone.
    package var homecomingNextBaseline: String { "\(homecoming)/baseline.next.json" }
}

/// The guest half of bringing the VM's edits home: the project tree as a
/// tar on stdout, links stored as links (never followed), hard links as
/// plain files, the box-only build folders and caches
/// (``BoxGuestPlan/copySkippedFolders``, at any depth) and other file
/// systems left out.
package enum BoxProjectExport {
    package static func guestArguments(projectPath: String) -> [String] {
        var tar = [
            "tar", "--create", "--file=-", "--format=gnu", "--numeric-owner", "--one-file-system",
            "--hard-dereference", "--no-wildcards",
        ]
        tar += BoxGuestPlan.copySkippedFolders.map { "--exclude=\($0)" }
        // rv's own seat refs stay in the box (packed ones are dropped on
        // the Mac, BoxVMHomecoming).
        tar += BoxGuestPlan.seatRefFolders.map { "--exclude=\($0)" }
        tar.append(".")
        return ["/bin/sh", "-c", "cd -- \"$1\" && shift && exec \"$@\"", "rv-export", projectPath] + tar
    }
}

// MARK: - Output to one run (1.6)

/// Frames waiting for one run's socket. The holder never writes a socket
/// while it holds a lock: frames queue here and a writer per connection
/// drains them. A run that stops reading (a stopped terminal, a stuck
/// pipe) fills its queue up to `limit`; past that it is dropped, and the
/// rest of the holder never waits for it.
package struct BoxOutboundQueue: Equatable, Sendable {
    package static let defaultLimit = 8 << 20

    package let limit: Int
    package private(set) var frames: [[UInt8]] = []
    package private(set) var bytes = 0
    /// Went past `limit` once: takes nothing more.
    package private(set) var overflowed = false

    package init(limit: Int = defaultLimit) {
        self.limit = limit
    }

    package var isEmpty: Bool { frames.isEmpty }

    /// False when the frame would take the queue past `limit` (it is then
    /// emptied and refuses everything: drop the run) or it overflowed before.
    package mutating func push(_ frame: [UInt8]) -> Bool {
        guard !overflowed else { return false }
        guard frame.count <= limit - bytes else {
            overflowed = true
            frames = []
            bytes = 0
            return false
        }
        frames.append(frame)
        bytes += frame.count
        return true
    }

    /// Everything queued, oldest first.
    package mutating func takeAll() -> [[UInt8]] {
        defer {
            frames = []
            bytes = 0
        }
        return frames
    }
}
