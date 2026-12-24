import RVDomain

/// The glance row a finding belongs to, as the page's catalog groups them.
public enum DoctorRow: String, Equatable, Sendable {
    case rvd
    case agents
    case rules
    case boxes
}

/// Who says yes to a check's fix (the page's legend).
public enum DoctorFixTier: String, Equatable, Sendable {
    /// One yes at a terminal runs it.
    case oneYes = "y"
    /// macOS asks for the admin password once, for every admin fix together.
    case password = "pw"
    /// The person types the fix; rv only names it.
    case you
    /// Nothing to run: rv explains.
    case info
}

/// One binary a re-pin names, checked again as root right before the
/// manifest is written.
public struct DoctorPinnedBinary: Equatable, Sendable {
    /// Manifest role (`service`, `workspaceHost`, `cli`).
    public var role: String
    public var path: String
    public var identifier: String

    public init(role: String, path: String, identifier: String) {
        self.role = role
        self.path = path
        self.identifier = identifier
    }
}

/// Everything the password step of a same-team re-pin needs, decided by
/// the re-pin rule (`TrustRepinRule`). Plain values: the privileged
/// command is built from these alone.
public struct DoctorRepin: Equatable, Sendable {
    /// The Developer ID team the manifest already names and every binary
    /// is signed by.
    public var team: String
    /// The certificate's organization (`Bebop`), when rv could read it.
    public var teamName: String?
    /// The binaries the new manifest pins.
    public var binaries: [DoctorPinnedBinary]
    /// The manifest to write, byte for byte.
    public var manifest: String
    /// SHA-256 of the manifest doctor read; the root step refuses to write
    /// over one that changed since.
    public var previousSHA256: String

    public init(team: String, teamName: String?, binaries: [DoctorPinnedBinary], manifest: String, previousSHA256: String) {
        self.team = team
        self.teamName = teamName
        self.binaries = binaries
        self.manifest = manifest
        self.previousSHA256 = previousSHA256
    }

    /// `Bebop (5V273URY46)`, or the team id alone.
    public var signer: String { teamName.map { "\($0) (\(team))" } ?? team }

    /// `rv, rvd and the box helper`, in a fixed order.
    public var components: String {
        let names = ["cli": "rv", "service": "rvd", "workspaceHost": "the box helper"]
        let order = ["cli", "service", "workspaceHost"]
        let words = order.filter { role in binaries.contains { $0.role == role } }.compactMap { names[$0] }
        switch words.count {
        case 0: return "rv"
        case 1: return words[0]
        default: return words.dropLast().joined(separator: ", ") + " and " + (words.last ?? "")
        }
    }
}

/// What a check's yes runs. The password ones run together, behind one
/// prompt, after the list is shown.
public enum DoctorCheckAction: Equatable, Sendable {
    /// Rewrite the admin trust manifest to pin this build's team.
    case repin(DoctorRepin)
    /// Register the approvals custodian with launchd again (`rv setup`'s step).
    case reloadCustodian
    /// Move old box image files nothing has attached to rv's trash
    /// (`rv box tidy`'s code; attached images are never touched).
    case tidyImageFiles(count: Int)
    /// Download this rv's agent image (`rv-microvm prepare`).
    case prepareAgentImage(reference: String, version: String)
    /// Restart the judge pool through launchd.
    case restartJudge
    /// Rename folders rv set aside for a box that is gone back to their old
    /// names, each only while nothing is there (never deletes).
    case putBackFolders([DoctorPutBack])
    /// Turn off box micro-VMs an earlier rv left on with no box helper
    /// (SIGTERM to each `rv-microvm hold`, read again first; disks stay).
    case stopVMs([DoctorVMOn])
    /// Turn rv's plugin on with the agent's own command
    /// (`openclaw plugins enable rv-guard`): it keeps a new plugin off.
    case turnOnPlugin(HookHost)

    /// The tier its yes belongs to.
    public var tier: DoctorFixTier {
        if case .repin = self { return .password }
        return .oneYes
    }

    /// The step as the list before the question shows it.
    public var step: String {
        switch self {
        case .repin(let repin): "Pin \(repin.components) to \(repin.signer)"
        case .reloadCustodian: "Start RVApprovals again"
        case .tidyImageFiles(let count):
            count == 1 ? "Clear 1 old box image file" : "Clear \(count) old box image files"
        case .prepareAgentImage(_, let version): "Download the agent image \(version)"
        case .restartJudge: "Restart the judge pool"
        case .putBackFolders(let folders):
            folders.count == 1 ? "Put 1 folder back where it was" : "Put \(folders.count) folders back where they were"
        case .stopVMs(let vms):
            vms.count == 1 ? "Turn off 1 box VM left on" : "Turn off \(vms.count) box VMs left on"
        case .turnOnPlugin(let host): "Turn on rv's plugin in \(host.agentName)"
        }
    }
}

/// One more thing doctor checks (PR 7: the password fixes and the rest),
/// with its glance finding, its `--details` line and its `--json` row.
public struct DoctorMoreCheck: Equatable, Sendable {
    /// Stable machine id (`trust-pin`, `microvm-disk`).
    public var id: String
    public var row: DoctorRow
    public var severity: DoctorProblemSeverity
    /// The glance finding: one line, in plain words.
    public var what: String
    /// Grey lines under the finding (unwrapped).
    public var body: [String]
    /// The one `--details` line: what doctor looked at and found.
    public var detail: String
    /// What the row shows (`judge not answering`), when the row should say.
    public var rowNote: String?
    /// The printed fix: a command to copy, or words.
    public var fix: String?
    /// `fix` is a command, even when it isn't an rv command.
    public var fixIsCommand: Bool
    public var tier: DoctorFixTier
    /// What a yes runs; nil when the person fixes it or rv only explains.
    public var action: DoctorCheckAction?
    /// Ids of older doctor problem rows this check says better; they are
    /// not shown twice.
    public var supersedes: Set<String>

    public init(
        id: String, row: DoctorRow, severity: DoctorProblemSeverity, what: String, body: [String] = [],
        detail: String, rowNote: String? = nil, fix: String? = nil, fixIsCommand: Bool = false,
        tier: DoctorFixTier, action: DoctorCheckAction? = nil, supersedes: Set<String> = []
    ) {
        self.id = id
        self.row = row
        self.severity = severity
        self.what = what
        self.body = body
        self.detail = detail
        self.rowNote = rowNote
        self.fix = fix
        self.fixIsCommand = fixIsCommand
        self.tier = tier
        self.action = action
        self.supersedes = supersedes
    }
}
