/// One running box helper (`rv-workspace-host`) as a scan of this user's
/// processes read it. Each check is three-valued: `true` and `false` are
/// what the kernel or code signing said, `nil` is a check that could not
/// answer. A nil never reads as healthy and never makes a helper a fix
/// target (`verdict`).
///
/// The bug this exists for (2026-12-11): rv's binaries were replaced while
/// a helper from the previous build kept running. Its file on disk was no
/// longer the code it runs, so code signing (and peer trust) refused it,
/// and every box start read as a bad trust pin.
public struct BoxHelperFacts: Equatable, Sendable {
    /// The process id.
    public var pid: Int32
    /// When the process started, as the kernel records it: with the pid,
    /// what tells this process from a later one that reuses its pid.
    public var startSeconds: UInt64
    public var startMicroseconds: UInt64
    /// The project folder from its `--workspace` argument; nil when its
    /// arguments could not be read.
    public var workspace: String?
    /// The file the kernel says it runs; nil when unreadable.
    public var executablePath: String?
    /// The file at its path was replaced (or removed) after it started.
    public var replacedSinceLaunch: Bool?
    /// A dynamic code-signing check of the running process failed.
    public var signatureInvalid: Bool?
    /// It runs from another path than the helper this rv launches.
    public var otherInstall: Bool?
    /// A live process (an agent) is attached to it: it has children.
    public var attached: Bool?

    public init(
        pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64 = 0, workspace: String? = nil,
        executablePath: String? = nil, replacedSinceLaunch: Bool? = nil, signatureInvalid: Bool? = nil,
        otherInstall: Bool? = nil, attached: Bool? = nil
    ) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
        self.workspace = workspace
        self.executablePath = executablePath
        self.replacedSinceLaunch = replacedSinceLaunch
        self.signatureInvalid = signatureInvalid
        self.otherInstall = otherInstall
        self.attached = attached
    }

    /// Stale on any definite reason; current only when every check
    /// answered no; otherwise unknown. Running from another path (a dev
    /// build's sibling, a second install) is not a reason on its own: the
    /// installed helper is the one boxes use, and a doctor run from
    /// `.build/debug` must not call it older (Mac test of PR 740, 11 Dec).
    /// `otherInstall` stays a fact for `--details`.
    public var verdict: BoxHelperVerdict {
        var reasons: [BoxHelperStaleReason] = []
        if replacedSinceLaunch == true { reasons.append(.replaced) }
        if signatureInvalid == true { reasons.append(.signatureInvalid) }
        if reasons.isEmpty == false { return .stale(reasons) }
        if replacedSinceLaunch == false, signatureInvalid == false { return .current }
        return .unknown
    }

    /// Stale and known to have nothing attached: safe to stop in a batch
    /// after one yes. An unknown attachment needs the person.
    public var isBatchStoppable: Bool { verdict.isStale && attached == false }

    /// The same process as `other`: pid and start time.
    public func isSameProcess(as other: BoxHelperFacts) -> Bool {
        pid == other.pid && startSeconds == other.startSeconds && startMicroseconds == other.startMicroseconds
    }
}

/// Why a running helper can't be trusted.
public enum BoxHelperStaleReason: String, Equatable, Sendable {
    /// Its file on disk was replaced since it started (an update).
    case replaced
    /// Code signing refuses the running process.
    case signatureInvalid = "signature-invalid"
    /// It is not the helper this rv launches.
    case otherInstall = "other-install"
}

/// What a running helper is.
public enum BoxHelperVerdict: Equatable, Sendable {
    /// Every check answered and none failed.
    case current
    /// At least one definite reason rv won't trust it.
    case stale([BoxHelperStaleReason])
    /// No definite reason, but a check could not answer.
    case unknown

    public var isStale: Bool {
        if case .stale = self { return true }
        return false
    }
}

/// One scan for running box helpers.
public enum BoxHelperScan: Equatable, Sendable {
    /// No box helpers on this platform.
    case notApplicable
    /// The process list itself could not be read.
    case unavailable
    /// Every helper found; `unreadable` counts this user's processes that
    /// could not be read well enough to tell whether they are helpers.
    case scanned([BoxHelperFacts], unreadable: Int)

    /// Helpers rv won't trust.
    public var stale: [BoxHelperFacts] {
        guard case .scanned(let helpers, _) = self else { return [] }
        return helpers.filter { $0.verdict.isStale }
    }
}
