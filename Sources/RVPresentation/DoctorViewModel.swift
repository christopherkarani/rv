import RVDomain

/// Reachability and compatibility of the evaluation service.
public enum DoctorServiceState: String, Equatable, Sendable {
    case running
    case down
    case skew
    case notInstalled = "not-installed"
}

/// Installation state at an rv-owned Host adapter path.
///
/// Shared by setup inspection, uninstall, and doctor rendering so those
/// surfaces cannot drift apart.
public enum DoctorHostState: String, Equatable, Sendable {
    case missing
    case wired
    case occupied
    case absentFile = "absent-file"
    case broken
}

/// Readability of rv's configuration directory.
public enum DoctorConfigState: String, Equatable, Sendable {
    case readable
    case unreadable
}

/// Registration state of the rvd LaunchAgent.
public enum DoctorLaunchAgentState: String, Equatable, Sendable {
    case loaded
    case installed
    case missing
}

/// Protection level rv can truthfully claim.
public enum DoctorProtectionGrade: String, Equatable, Sendable {
    case hook
}

/// Whether a named host has the file-tool door as well as the shell door.
public enum DoctorFileToolsState: String, Equatable, Sendable {
    case wired
    case shellOnly = "shell-only"
    case notApplicable = "n-a"
}

/// Whether this CLI can load and compile the core packs locally. Diagnostic
/// only: hooks never evaluate in-process, so a down `rvd` denies every hook
/// regardless of this state.
public enum DoctorFallbackState: String, Equatable, Sendable {
    case ready
    case unavailable
}

/// Integrity state of the pack registry used for health decisions.
public enum DoctorPackRegistryState: String, Equatable, Sendable {
    case ready
    case broken
}

/// Would the hooks trust the installed `rvd`? A static check of its bytes
/// against the active trust source (`manifest`, `sibling-pin`, `invalid`).
public struct DoctorServiceTrust: Equatable, Sendable {
    public var source: String
    public var satisfied: Bool
    /// Why the hooks would reject the installed rvd; nil when satisfied.
    public var reason: String?

    public init(source: String, satisfied: Bool, reason: String?) {
        self.source = source
        self.satisfied = satisfied
        self.reason = reason
    }
}

/// Service facts rendered by doctor.
public struct DoctorServiceView: Equatable, Sendable {
    /// Current service reachability and compatibility.
    public var state: DoctorServiceState
    /// Negotiated IPC protocol name.
    public var protocolName: String
    /// Service version observed from the peer, when one replied.
    public var serviceSemver: String?
    /// Mach service label.
    public var label: String
    /// Local core-pack readiness (not a hook fallback; there is none).
    public var fallback: DoctorFallbackState
    /// LaunchAgent registration state.
    public var launchAgent: DoctorLaunchAgentState
    /// Sanitized operator-facing warning.
    public var warning: String?
    /// One-line repair hint when the service is not running cleanly.
    public var fix: String?
    /// Installed-rvd trust verdict; nil when not evaluated.
    public var trust: DoctorServiceTrust?

    /// Creates the service facts for a doctor snapshot.
    public init(
        state: DoctorServiceState,
        protocolName: String,
        serviceSemver: String?,
        label: String,
        fallback: DoctorFallbackState,
        launchAgent: DoctorLaunchAgentState,
        warning: String? = nil,
        fix: String? = nil,
        trust: DoctorServiceTrust? = nil
    ) {
        self.trust = trust
        self.state = state
        self.protocolName = protocolName
        self.serviceSemver = serviceSemver
        self.label = label
        self.fallback = fallback
        self.launchAgent = launchAgent
        self.warning = warning
        self.fix = fix
    }
}

/// Pack facts derived from enabled IDs and registry integrity.
public struct DoctorPacksView: Equatable, Sendable {
    /// Enabled pack IDs in stable order.
    public var enabled: [PackID]
    /// Pack registry integrity.
    public var registry: DoctorPackRegistryState

    /// Creates pack facts and normalizes enabled-pack ordering.
    public init(
        enabled: [PackID],
        registry: DoctorPackRegistryState
    ) {
        self.enabled = enabled.sorted { $0.rawValue < $1.rawValue }
        self.registry = registry
    }

    /// Day-one pack IDs that are not enabled.
    public var missingDayOne: [PackID] {
        dayOnePackIDs.filter { enabled.contains($0) == false }
    }

    /// Enabled packs outside the day-one set.
    public var extrasEnabled: [PackID] {
        enabled.filter { dayOnePackIDs.contains($0) == false }
    }

    /// Enabled day-one packs (stable order).
    public var dayOneEnabled: [PackID] {
        dayOnePackIDs.filter { enabled.contains($0) }
    }

    /// Whether the registry is healthy and all day-one packs are enabled.
    public var areDayOnePacksReady: Bool {
        registry == .ready && missingDayOne.isEmpty
    }
}

/// One Host adapter fact rendered by doctor.
public struct DoctorHostView: Equatable, Sendable {
    /// Supported Host.
    public var host: HookHost
    /// Installation state at the Host's owned path.
    public var state: DoctorHostState
    /// File-tool wiring for Claude / Cursor / Grok. Other hosts are not applicable.
    public var fileTools: DoctorFileToolsState

    /// Creates a Host adapter fact.
    public init(
        host: HookHost,
        state: DoctorHostState,
        fileTools: DoctorFileToolsState = .notApplicable
    ) {
        self.host = host
        self.state = state
        self.fileTools = fileTools
    }
}

/// Counts behind `rv workspace leftovers`.
public struct DoctorLeftoversSummary: Equatable, Sendable {
    /// Workspace sessions the lifecycle log never closed.
    public var sessions: Int
    /// Attached rv images no live host owns; nil when `hdiutil info` failed.
    public var strandedImages: Int?
    /// rv image files in the temporary directory that nothing has attached.
    public var unattachedImageFiles: Int
    /// Folders a stranded rv image is mounted over with no session record:
    /// their own files are hidden until it is detached.
    public var hiddenFolders: [String]
    /// The runs behind `sessions`, each by its folder, when doctor read them.
    public var unfinished: [DoctorUnfinishedRun]
    /// Project folders rv set aside for a box that is gone (`.rv-saved-*`).
    public var parked: [DoctorParkedFolder]
    /// rv's box lifecycle log was read (or there is none): `unfinished`
    /// is the whole list. False: a run may be missing from it.
    public var runsKnown: Bool = true

    /// Creates leftover counts.
    public init(
        sessions: Int, strandedImages: Int?, unattachedImageFiles: Int, hiddenFolders: [String] = [],
        unfinished: [DoctorUnfinishedRun] = [], parked: [DoctorParkedFolder] = []
    ) {
        self.sessions = sessions
        self.strandedImages = strandedImages
        self.unattachedImageFiles = unattachedImageFiles
        self.hiddenFolders = hiddenFolders
        self.unfinished = unfinished
        self.parked = parked
    }

    /// Whether every count is known to be zero.
    public var isEmpty: Bool {
        sessions == 0 && strandedImages == 0 && unattachedImageFiles == 0 && parked.isEmpty
    }
}

/// A project folder rv renamed aside while a box was open, whose box is
/// gone: the files are there, hidden by the dot in the name.
public struct DoctorParkedFolder: Equatable, Sendable {
    /// As a command takes it: `~/.rv-saved-2E521242F740`.
    public var path: String
    /// When it last changed (`14 Jul`), only when that is not today.
    public var since: String?
    /// Its old name as a command takes it (`~/rv_test`), when rv knows it.
    public var was: String?
    /// One yes puts it back: rv knows its old name and nothing is there.
    public var putBack: DoctorPutBack?
    /// `was` comes from the folder's git remote, not rv's records.
    public var guessed: Bool

    public init(
        path: String, since: String? = nil, was: String? = nil, putBack: DoctorPutBack? = nil, guessed: Bool = false
    ) {
        self.path = path
        self.since = since
        self.was = was
        self.putBack = putBack
        self.guessed = was != nil && guessed
    }
}

/// One set-aside folder doctor may rename back, by full paths: the
/// `.rv-saved-*` folder and the free name it had before its box.
public struct DoctorPutBack: Equatable, Sendable {
    public var saved: String
    public var original: String

    public init(saved: String, original: String) {
        self.saved = saved
        self.original = original
    }
}

/// A box run whose changes were never kept or dropped.
public struct DoctorUnfinishedRun: Equatable, Sendable {
    /// Its folder, home-relative (`ncba_demo`).
    public var place: String
    /// The folder as a command takes it (`~/ncba_demo`).
    public var path: String
    /// The day it last moved (`19 Nov`), only when that is not today.
    public var since: String?
    /// rv can't tell which box owns it, so it won't recover it on its own.
    public var blocked: Bool

    public init(place: String, path: String, since: String? = nil, blocked: Bool = false) {
        self.place = place
        self.path = path
        self.since = since
        self.blocked = blocked
    }
}

/// How badly an install problem breaks hooks.
public enum DoctorProblemSeverity: String, Equatable, Sendable {
    /// Hooks may still work; worth fixing.
    case warn
    /// Hooks are, or will be, denied until this is fixed.
    case fail
}

/// One install/runtime problem doctor found, with a copy-pasteable repair.
public struct DoctorProblem: Equatable, Sendable {
    /// Stable machine id (e.g. `launchd-domain`).
    public var id: String
    /// Severity used for exit status and ink.
    public var severity: DoctorProblemSeverity
    /// One-line description of what is wrong.
    public var summary: String
    /// One-line repair hint.
    public var fix: String

    /// Creates a doctor problem row.
    public init(id: String, severity: DoctorProblemSeverity, summary: String, fix: String) {
        self.id = id
        self.severity = severity
        self.summary = summary
        self.fix = fix
    }
}

/// Workspace leftovers as doctor reports them. Informational: never grades health.
public enum DoctorLeftoversView: Equatable, Sendable {
    /// Contained workspaces exist only on macOS.
    case notApplicable
    /// Leftover counts on a platform with contained workspaces.
    case summary(DoctorLeftoversSummary)
}

/// Which wall a box gets on this machine (`LinuxWallChoice` on Linux).
/// Informational: never grades health; a machine that cannot box runs
/// agents on the lean defaults.
public struct DoctorBoxView: Equatable, Sendable {
    /// Machine name: `firecracker`, `agent-cage`, `namespace-wall`, `none`.
    public var wall: String
    /// One line: the wall, then what it leaves open or what would get a
    /// stronger one.
    public var line: String

    public init(wall: String, line: String) {
        self.wall = wall
        self.line = line
    }
}

/// Complete read-only health model for doctor output.
public struct DoctorViewModel: Equatable, Sendable {
    /// Service health facts.
    public var service: DoctorServiceView
    /// Pack health facts.
    public var packs: DoctorPacksView
    /// Host adapter facts in display order.
    public var hosts: [DoctorHostView]
    /// Configuration-directory readability.
    public var config: DoctorConfigState
    /// Truthful protection grade.
    public var grade: DoctorProtectionGrade
    /// Effective safety posture.
    public var safety: SafetyLevel
    /// Whether the denial ledger is writing.
    public var blocksEnabled: Bool
    /// Whether the judge runs at all (`judge.mode` `shadow` or `live`);
    /// false is off, the default.
    public var judgeEnabled: Bool = false
    /// Whether the judge decides (`judge.mode` `live`); false while enabled
    /// is shadow: it scores and logs, never stops or asks.
    public var judgeLive: Bool = false
    /// Workspace leftovers, when the caller probed for them.
    public var leftovers: DoctorLeftoversView?
    /// The box wall this machine gets, when the caller probed for it.
    public var box: DoctorBoxView? = nil
    /// Running box helpers, when the caller probed for them. A stale one
    /// (an older rv's, still running) keeps every box from opening.
    public var boxHelpers: DoctorBoxHelpersView? = nil
    /// Project micro-VMs still on, by folder (`rv-microvm hold`).
    public var vmsOn: [DoctorVMOn] = []
    /// How fast rvd answers hooks and what hooks noted when it did not,
    /// when the caller timed it.
    public var speed: DoctorSpeedView? = nil
    /// Install/runtime problems in display order; empty when none were found.
    public var problems: [DoctorProblem]
    /// The machine-wide guard mode in rv's words, `guarding` (enforce) or
    /// `watching` (observe), when doctor read it.
    public var modeWord: String? = nil
    /// Proof calls through each wired agent's own hook (`HookProof`), when
    /// doctor ran them. A proof that is not a stop fails doctor.
    public var proofs: [HookProofResult]? = nil
    /// When each agent last asked rv about a call of its own, over the last
    /// `DoctorAsked.days` days; an agent that did not ask is missing. Nil
    /// when doctor did not look, or rv keeps no log.
    public var asked: [HookHost: DoctorAsked]? = nil
    /// Agents rv wired before (`WiredAgentsRecord`) that it no longer finds.
    public var lostHooks: [HookHost] = []
    /// Agents rv wired before that are here, with settings that no longer
    /// name its hook or name an older rv's: they run without asking it.
    public var strippedHooks: [HookHost] = []
    /// The rest of doctor's checks (`DoctorMoreCheck`), each in its row.
    public var checks: [DoctorMoreCheck] = []
    /// `agent image 2026.12.1` when this rv's agent image is prepared:
    /// the Boxes row then reads `ready · agent image …` (doctor mockup).
    /// Boxes still running an agent whose window is gone.
    public var windowless: [DoctorWindowlessBox] = []
    public var agentImageReady: String? = nil
    /// The last 7 days of doctor history in one line; nil when nothing broke.
    public var week: DoctorWeekSummary? = nil
    /// rvd's own health log over the last day in one line (`1 hang
    /// (restarted itself); 1204 calls, 3 over 1 s`); nil when it was quiet.
    public var rvdHealth: String? = nil
    /// rvd's answer rate over the last week (`rvd, last 7 days: 99.94% ·
    /// 2 stalls`, or `... no calls yet`); nil when doctor did not read it.
    public var rvdUptime: String? = nil
    /// Every call answered and no stall, restart or exit all week. The
    /// glance then leaves the uptime line out, as the doctor mockup does
    /// (`--details` still shows it).
    public var rvdUptimePerfect: Bool = false
    /// `rv observe on` is in force (`guard.observe = "all"`): nothing
    /// stops, so a proof that answered allow is an agent being watched,
    /// not a broken hook.
    public var observingAll: Bool = false

    /// Creates a complete doctor health model.
    public init(
        service: DoctorServiceView,
        packs: DoctorPacksView,
        hosts: [DoctorHostView],
        config: DoctorConfigState,
        grade: DoctorProtectionGrade = .hook,
        safety: SafetyLevel = .normal,
        blocksEnabled: Bool = true,
        judgeEnabled: Bool = false,
        judgeLive: Bool = false,
        leftovers: DoctorLeftoversView? = nil,
        problems: [DoctorProblem] = []
    ) {
        self.service = service
        self.packs = packs
        self.hosts = hosts
        self.config = config
        self.grade = grade
        self.safety = safety
        self.blocksEnabled = blocksEnabled
        self.judgeEnabled = judgeEnabled
        self.judgeLive = judgeLive
        self.leftovers = leftovers
        self.problems = problems
    }

    /// rv's own rules are missing or damaged: the registry is broken, or
    /// this machine can't load the core packs. Reinstalling fixes both.
    public var rulesDidNotLoad: Bool {
        packs.registry == .broken || service.fallback != .ready
    }

    /// Whether doctor should return a successful exit code. Graded from
    /// the worst component: the service must be running (down, skew, and
    /// not-installed all fail: hooks have no in-process fallback), local
    /// core packs must load, packs must be ready, config readable, and no
    /// install problem may be failing, and no stale box helper may be
    /// running. An agent rv never wired does not grade health (setup is the
    /// remedy), one that lost rv's hook does; a helper scan that could not
    /// run does not. While `rv observe on` is in force, a hook that answered
    /// allow did its job.
    public var isHealthy: Bool {
        service.state == .running
            && service.fallback == .ready
            && config == .readable
            && packs.areDayOnePacksReady
            && problems.allSatisfy { $0.severity != .fail }
            && (boxHelpers?.stale.isEmpty ?? true)
            && unprovedHosts.isEmpty
            && lostHooks.isEmpty && strippedHooks.isEmpty
            && (speed?.isHealthy ?? true)
            && checks.allSatisfy { $0.severity != .fail }
    }
}

/// 22 Dec, Pantaa_Website: a box still running an agent whose window is
/// gone (a seat in its roster that no live rv claims, not one stepped
/// away on purpose). A new start there can't get in until it ends.
public struct DoctorWindowlessBox: Equatable, Sendable {
    /// Its folder, home-relative (`CodingProjects/Pantaa_Website`).
    public var place: String
    /// The folder as a command takes it (`~/CodingProjects/Pantaa_Website`).
    public var path: String
    /// The agents with no window (`claude`).
    public var agents: [String]

    public init(place: String, path: String, agents: [String]) {
        self.place = place
        self.path = path
        self.agents = agents
    }
}

/// A project's micro-VM still on.
public struct DoctorVMOn: Equatable, Sendable {
    /// Its folder, home-relative (`rv-qa-box-pi`).
    public var place: String
    /// The folder as a command takes it (`~/rv-qa-box-pi`).
    public var path: String
    public var memoryMiB: Int?
    /// The `rv-microvm hold` process and its full `--workspace`, for the
    /// fix that turns it off (read again before the signal).
    public var pid: Int32
    public var workspace: String
    /// Its holder's own seat list says nobody is in it (false: unknown or
    /// someone is). Only an empty one is ever turned off.
    public var empty: Bool
    /// When it was turned on (`03:11`, `18 Dec 21:50`), for `--details`.
    public var since: String?
    /// An earlier rv runs it: that rv sleeps an idle VM, then stops it
    /// after a day.
    public var olderRv: Bool

    public init(
        place: String, path: String, memoryMiB: Int? = nil, pid: Int32 = 0, workspace: String = "", empty: Bool = false,
        since: String? = nil, olderRv: Bool = false
    ) {
        self.place = place
        self.path = path
        self.memoryMiB = memoryMiB
        self.pid = pid
        self.workspace = workspace
        self.empty = empty
        self.since = since
        self.olderRv = olderRv
    }
}

extension DoctorViewModel {
    /// Micro-VMs on whose folder no box helper runs: an earlier rv left
    /// them on, and nothing reaches them through a box any more. Only one
    /// whose own seat list says it is empty, only when the box leftovers
    /// were read, and only when the helper scan finished with nothing unreadable (an unknown
    /// scan could hide the helper of a box in use), and never one whose
    /// folder has a run that never finished: that run's own recovery owns
    /// it, so its changes are not put at risk here.
    public var vmsLeftOn: [DoctorVMOn] {
        guard case .checked(let helpers, let unreadable) = boxHelpers, unreadable == 0,
              helpers.allSatisfy({ $0.place != nil }),
              case .summary(let summary) = leftovers, summary.runsKnown
        else { return [] }
        let claimed = Set(helpers.compactMap(\.place)).union(summary.unfinished.map(\.place))
        return vmsOn.filter { $0.empty && claimed.contains($0.place) == false }
    }

    /// Whether doctor read everything a VM's fate depends on: every
    /// process (no helper hidden), every helper's folder, and a whole box
    /// log (no unfinished run hidden).
    var vmCheckComplete: Bool {
        guard case .checked(let helpers, let unreadable) = boxHelpers, unreadable == 0,
              helpers.allSatisfy({ $0.place != nil }),
              case .summary(let summary) = leftovers, summary.runsKnown
        else { return false }
        return true
    }

    /// Micro-VMs on with no box helper and no unfinished run, all of that
    /// read in full, whose own seat list is gone or unclear: rv can't tell
    /// if anyone is in one, so the person is asked (default no).
    public var vmsUnsure: [DoctorVMOn] {
        guard vmCheckComplete else { return [] }
        return vmsOn.filter { unclaimed($0) && $0.empty == false }
    }

    /// Micro-VMs no known box or run claims when doctor could not read
    /// everything (a process, a helper's folder, the box log): said, left
    /// alone, never asked about.
    public var vmsUnchecked: [DoctorVMOn] {
        guard vmCheckComplete == false, case .checked = boxHelpers else { return [] }
        return vmsOn.filter(unclaimed)
    }

    private func unclaimed(_ vm: DoctorVMOn) -> Bool {
        var claimed = Set(vmsLeftOn.map(\.place))
        if case .checked(let helpers, _) = boxHelpers { claimed.formUnion(helpers.compactMap(\.place)) }
        if case .summary(let summary) = leftovers { claimed.formUnion(summary.unfinished.map(\.place)) }
        return claimed.contains(vm.place) == false
    }

    /// Micro-VMs on beside a run that never finished.
    public var vmsWithUnfinishedRuns: [DoctorVMOn] {
        guard case .summary(let summary) = leftovers else { return [] }
        let runs = Set(summary.unfinished.map(\.place))
        return vmsOn.filter { runs.contains($0.place) }
    }
}

/// `2 GB`, `1.5 GB`, `512 MB`.
public enum DoctorMemoryWords {
    public static func memory(_ mib: Int) -> String {
        guard mib >= 1024 else { return "\(mib) MB" }
        let tenths = (mib * 10 + 512) / 1024
        return tenths % 10 == 0 ? "\(tenths / 10) GB" : "\(tenths / 10).\(tenths % 10) GB"
    }
}
