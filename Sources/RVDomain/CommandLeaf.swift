/// Every command `rv` runs, by the words a person types, and what each may do
/// to rv itself: one row per command. A new command fails the tests until it
/// has a row (`CommandLeafTreeTests`), and a row does not compile until
/// someone says what it may do: the switch has no `default`. The
/// self-protection guard reads it for a typed command and for one in a
/// script; the tests hold the parser, the help pages and the command shapes
/// to it.
public enum CommandLeaf: String, CaseIterable, Sendable {
    case run
    case claude
    case codex
    case agy
    case pi
    case opencode
    case workspaceStart = "workspace start"
    case workspaceAttach = "workspace attach"
    case workspaceStatus = "workspace status"
    case workspaceClose = "workspace close"
    case workspaceRun = "workspace run"
    case workspaceAgent = "workspace agent"
    case workspaceCustom = "workspace custom"
    case workspaceTui = "workspace tui"
    case workspaceAbandon = "workspace abandon"
    case workspaceLeftovers = "workspace leftovers"
    case workspaceVms = "workspace vms"
    case workspaceUpload = "workspace upload"
    case workspaceDownload = "workspace download"
    case box
    case browser
    case test
    case `try` = "try"
    case term
    case status
    case wait
    case undo
    case review
    case explain
    case check
    case prompt
    case news
    case week
    case tune
    case packsList = "packs list"
    case packsEnable = "packs enable"
    case packsDisable = "packs disable"
    case packsInfo = "packs info"
    case packsTest = "packs test"
    case packsNew = "packs new"
    case protect
    case policyShow = "policy show"
    case policyList = "policy list"
    case policyDraft = "policy draft"
    case policyValidate = "policy validate"
    case policyExport = "policy export"
    case policyApply = "policy apply"
    case policyRollback = "policy rollback"
    case policyCheck = "policy check"
    case policyCeilingShow = "policy ceiling show"
    case policyCeilingSet = "policy ceiling set"
    case policyStatus = "policy status"
    case policyResetLog = "policy reset-log"
    case ruleAdd = "rule add"
    case ruleKeep = "rule keep"
    case ruleUndo = "rule undo"
    case scan
    case scanSessions = "scan sessions"
    case serviceStatus = "service status"
    case serviceStart = "service start"
    case serviceRestart = "service restart"
    case hook
    case setup
    case setupKeys = "setup keys"
    case `init` = "init"
    case uninstall
    case upgrade
    case doctor
    case doctorHistory = "doctor history"
    case allowOnceRedeem = "allow-once redeem"
    case allowOnceMint = "allow-once mint"
    case allowOnceList = "allow-once list"
    case allowOnceClear = "allow-once clear"
    case allowlistAdd = "allowlist add"
    case allowlistAddCommand = "allowlist add-command"
    case allowlistRemove = "allowlist remove"
    case allowlistList = "allowlist list"
    case allowlistValidate = "allowlist validate"
    case egressPending = "egress pending"
    case egressShow = "egress show"
    case egressApprove = "egress approve"
    case egressDeny = "egress deny"
    case egressDenials = "egress denials"
    case safety
    case proposalsList = "proposals list"
    case proposalsApprove = "proposals approve"
    case proposalsReject = "proposals reject"
    case blocks
    case log
    case hostList = "host list"
    case hostMode = "host mode"
    case hooks
    case pause
    case observe
    case analytics
    case auto
    case usage
    case auditTail = "audit tail"
    case auditExport = "audit export"
    case auditForward = "audit forward"
    case auditVerify = "audit verify"
    case connectLink = "connect link"
    case connectStatus = "connect status"
    case keep
    case secretsList = "secrets list"
    case secretsCheck = "secrets check"
    case secretsSet = "secrets set"
    case secretsEdit = "secrets edit"
    case secretsRemove = "secrets remove"
    case secretsOauthReset = "secrets oauth-reset"
    case secretsScan = "secrets scan"
    case secretsDescribe = "secrets describe"
    case secretsImport = "secrets import"
    case secretsHookInstall = "secrets hook install"
    case secretsHookUninstall = "secrets hook uninstall"
    case secretsHookRun = "secrets hook run"
    case secretsProviders = "secrets providers"
    case secretsGet = "secrets get"
    case secretsShow = "secrets show"
    case secretsExport = "secrets export"
    case keysList = "keys list"
    case keysRotate = "keys rotate"
    case keysFind = "keys find"
    case keysRemove = "keys remove"
    case keysWipeClipboard = "keys wipe-clipboard"
    case loginList = "login list"
    case loginCheck = "login check"
    case loginConnect = "login connect"
    case loginLogout = "login logout"
    case mcpList = "mcp list"
    case mcpCheck = "mcp check"
    case mcpAdd = "mcp add"
    case mcpFix = "mcp fix"
    case mcpRemove = "mcp remove"
    case mcpImport = "mcp import"
    case mcpSetup = "mcp setup"
    case mcpOnboard = "mcp onboard"
    case mcpServe = "mcp serve"
    case mcpPending = "mcp pending"
    case mcpApprove = "mcp approve"
    case mcpDeny = "mcp deny"
    case mcpTrust = "mcp trust"
    case mcpConnect = "mcp connect"
    case mcpCustodianInstall = "mcp custodian install"
    case mcpCustodianUninstall = "mcp custodian uninstall"
    case mcpCustodianStatus = "mcp custodian status"
    case managedStatus = "managed status"
    case managedVerify = "managed verify"
    case managedKeygen = "managed keygen"
    case managedSign = "managed sign"
    case report
    case operatorPropose = "operator propose"
    case operatorProposalStatus = "operator proposal-status"
    case help

    /// What running it does to what rv stops, holds or keeps.
    public enum Power: Sendable, CaseIterable {
        /// Starts something inside rv's walls.
        case runs
        /// Prints. Changes nothing rv relies on.
        case reads
        /// Makes rv stricter, or puts it back up. Anyone may, agents too.
        case tightens
        /// Asks the owner itself before it changes anything, so the guard
        /// leaves the asking to it.
        case asksThere
        /// Makes rv less strict, or changes what it holds, however it is
        /// spelled: the owner's, never an agent's.
        case loosens
        /// Its words decide (`rv protect git off`): the guard's
        /// `isWeakeningVerb` reads them.
        case depends
    }

    public var power: Power {
        switch self {
        case .run, .claude, .codex, .agy, .pi, .opencode, .workspaceStart, .workspaceAttach, .workspaceRun,
             .workspaceAgent, .workspaceCustom, .workspaceTui, .hook, .mcpServe:
            .runs
        case .workspaceStatus, .workspaceLeftovers, .workspaceVms, .test, .`try`, .status, .wait, .explain,
             .check, .prompt, .news, .week, .packsList, .packsInfo, .packsTest, .policyShow, .policyList,
             .policyValidate, .policyExport, .policyCheck, .policyCeilingShow, .policyStatus, .scan,
             .scanSessions, .serviceStatus, .doctor, .doctorHistory, .allowOnceList, .allowlistList,
             .allowlistValidate, .egressPending, .egressShow, .egressDenials, .proposalsList, .blocks, .log,
             .hostList, .auditTail, .auditExport, .auditVerify, .connectStatus, .secretsList, .secretsCheck,
             .secretsScan, .secretsDescribe, .secretsHookRun, .secretsProviders, .secretsGet, .secretsShow,
             .secretsExport, .keysList, .loginList, .loginCheck, .mcpList, .mcpCheck, .mcpPending,
             .mcpCustodianStatus, .managedStatus, .managedVerify, .managedKeygen, .report, .operatorPropose,
             .operatorProposalStatus, .help:
            .reads
        case .packsEnable, .ruleAdd, .serviceStart, .serviceRestart, .allowOnceClear, .allowlistRemove,
             .egressDeny, .secretsHookInstall, .mcpDeny, .keysWipeClipboard:
            .tightens
        case .undo, .workspaceAbandon, .mcpImport, .analytics:
            .asksThere
        // Move files across a box's wall, or bring its work home unreviewed.
        case .workspaceClose, .workspaceUpload, .workspaceDownload,
             // Write rv's own rules, take one away, or make one last.
             .packsNew, .policyApply, .policyCeilingSet, .ruleKeep, .ruleUndo, .managedSign,
             // Answer rv's questions. `reject` too: an agent must not clear
             // the owner's list.
             .allowOnceRedeem, .allowOnceMint, .egressApprove, .proposalsApprove, .proposalsReject, .mcpApprove,
             .mcpTrust,
             // Pick, replace or delete a key rv holds, or what checks for
             // them. `edit` widens a key's rules.
             .keep, .keysRotate, .keysFind, .keysRemove, .setupKeys, .secretsSet, .secretsEdit, .secretsRemove,
             .secretsOauthReset, .secretsHookUninstall, .mcpCustodianInstall, .mcpCustodianUninstall,
             // Sign the box's browser in to a site or out, or drive it.
             .browser,
             // Pick where the audit trail goes, or take rv off.
             .connectLink, .uninstall:
            .loosens
        case .box, .term, .review, .tune, .packsDisable, .protect, .policyDraft, .policyRollback,
             .policyResetLog, .setup, .`init`, .upgrade, .allowlistAdd, .allowlistAddCommand, .safety, .hostMode, .hooks,
             .pause, .observe, .auto, .usage, .auditForward, .secretsImport, .loginConnect, .loginLogout, .mcpAdd, .mcpFix,
             .mcpRemove, .mcpSetup, .mcpOnboard, .mcpConnect:
            .depends
        }
    }

    /// The words a person types after `rv`: `["secrets", "remove"]`.
    public var words: [String] { rawValue.split(separator: " ").map(String.init) }

    /// The command `words` (what follows `rv`, new names expanded) starts
    /// with: the longest spelling that fits.
    public static func named(by words: some Collection<String>) -> CommandLeaf? {
        for count in stride(from: min(longest, words.count), through: 1, by: -1) {
            if let leaf = CommandLeaf(rawValue: words.prefix(count).joined(separator: " ")) { return leaf }
        }
        return nil
    }

    /// `mcp custodian install`: no command is longer.
    private static let longest = 3
}
