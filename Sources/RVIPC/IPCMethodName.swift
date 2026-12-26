extension IPCMethod {
    /// What rvd's log calls this method.
    public var name: String {
        switch self {
        case .evaluate: "evaluate"
        case .hookEvaluate: "hookEvaluate"
        case .explain: "explain"
        case .classify: "classify"
        case .listPacks: "listPacks"
        case .setPackEnabled: "setPackEnabled"
        case .doctorSnapshot: "doctorSnapshot"
        case .policyStatus: "policyStatus"
        case .pendingList: "pendingList"
        case .pendingWatch: "pendingWatch"
        case .pendingResolve: "pendingResolve"
        case .rulePreview: "rulePreview"
        case .ruleSave: "ruleSave"
        case .proposeWorkspaceLaunch: "proposeWorkspaceLaunch"
        case .launchProposalStatus: "launchProposalStatus"
        case .attestTTYRedemption: "attestTTYRedemption"
        case .confirmOwnerAction: "confirmOwnerAction"
        case .mintAllowOnce: "mintAllowOnce"
        case .events: "events"
        case .proposeLoosen: "proposeLoosen"
        case .listProposals: "listProposals"
        case .decideProposal: "decideProposal"
        case .listBoxAsks: "listBoxAsks"
        case .decideBoxAsk: "decideBoxAsk"
        }
    }
}
