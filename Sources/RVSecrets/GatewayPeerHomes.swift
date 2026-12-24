import Foundation
import RVIsolationCore

/// One connection's answers to "is this peer in that group", asked once
/// per group however many presented entries name it.
struct GatewayPeerHomes {
    let peer: GatewayPeer
    let check: GatewayPeerCheck
    private var answers: [(group: ProcessGroupFact, verdict: GatewayPeerVerdict)] = []

    init(peer: GatewayPeer, check: GatewayPeerCheck) {
        self.peer = peer
        self.check = check
    }

    /// `.member` and the first of `homes` the peer is in. Otherwise
    /// `.unverifiable` when any group could not be read, else `.outsider`.
    /// No homes is `.unverifiable`: nothing bound, nothing to show.
    mutating func home(among homes: [ProcessGroupFact]) -> (verdict: GatewayPeerVerdict, group: ProcessGroupFact?) {
        var verdict = homes.isEmpty ? GatewayPeerVerdict.unverifiable : .outsider
        for group in homes {
            switch answer(group) {
            case .member: return (.member, group)
            case .unverifiable: verdict = .unverifiable
            case .outsider: continue
            }
        }
        return (verdict, nil)
    }

    private mutating func answer(_ group: ProcessGroupFact) -> GatewayPeerVerdict {
        if let known = answers.first(where: { $0.group == group }) { return known.verdict }
        let verdict = check.verify(peer, group)
        answers.append((group, verdict))
        return verdict
    }
}

extension SecretGateway {
    /// From now on a member of `holder`'s group may spend these placeholders
    /// too (`BoxHolderGroup` in RVIsolation). Their runtime's own group stays bound.
    func bind(_ placeholders: [SecretPlaceholder], boxHolder holder: ProcessGroupFact) {
        lock.lock()
        for placeholder in placeholders { entries[placeholder.token]?.boxHolder = holder }
        lock.unlock()
    }
}

extension SecretGateway.Entry {
    /// The groups whose processes may spend this entry: its runtime's
    /// first, then the box holder its launch joined.
    var homes: [ProcessGroupFact] { [processGroup, boxHolder].compactMap(\.self) }
}
