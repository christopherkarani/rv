#if canImport(SwiftUI) && canImport(AppKit)
import Foundation
import Observation
import RVDomain
import RVGlance
import RVIPC

/// The menu bar's proposal review (F2 seam of K2). A thin shell over
/// `ProposalReview`, like `UnlockReviewModel`: it runs the reducer's
/// commands and keeps the list fresh, backing off when rvd won't answer.
@MainActor
@Observable
public final class ProposalReviewModel {
    public private(set) var review = ProposalReview()
    public private(set) var now = Date()

    @ObservationIgnored private let bridge: any ProposalBridge
    @ObservationIgnored private let authenticator: any UnlockAuthenticator
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored public var onAsksChanged: (([ProposalID: GlanceProposalAsk]) -> Void)?
    @ObservationIgnored private var lastAsks: [ProposalID: GlanceProposalAsk] = [:]

    public init(bridge: any ProposalBridge, authenticator: any UnlockAuthenticator) {
        self.bridge = bridge
        self.authenticator = authenticator
    }

    public var sheet: ProposalSheet? {
        review.onSheet.map { ProposalSheet($0.item, challengeID: $0.challenge?.challengeID, now: now) }
    }

    public func start() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.send(.refreshRequested)
                let delay = self?.review.pollDelay ?? .seconds(4)
                try? await Task.sleep(for: delay)
            }
        }
    }

    public func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Opens the sheet. Touch ID waits for an Allow tap on it.
    public func open(id: ProposalID) {
        Task { await send(.openTapped(id: id)) }
    }

    public func approve(on challenge: UUID) {
        Task { await send(.approveTapped(challenge: challenge)) }
    }

    public func reject(on challenge: UUID) {
        Task { await send(.rejectTapped(challenge: challenge)) }
    }

    public func close() {
        Task { await send(.closeTapped) }
    }

    func send(_ event: ProposalReview.Event) async {
        now = Date()
        var queue = review.reduce(event)
        while !queue.isEmpty {
            let command = queue.removeFirst()
            if let reply = await ProposalReviewRunner.run(command, bridge: bridge, authenticator: authenticator) {
                now = Date()
                queue += review.reduce(reply)
            }
        }
        let asks = GlanceProposalAsk.asks(from: review.waiting)
        if asks != lastAsks {
            lastAsks = asks
            onAsksChanged?(asks)
        }
    }
}
#endif
