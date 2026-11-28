#if canImport(SwiftUI) && canImport(AppKit) && canImport(UserNotifications)
import AppKit
import RVGlance
import SwiftUI
import UserNotifications

/// Routes a tap on an unlock banner (K2). "Allow once…" and a plain tap
/// both open the sheet in a panel, showing the whole command; Touch ID
/// starts only when the person taps Allow there. A dismissal does nothing
/// and the command stays stopped. Set as the notification delegate at
/// launch, so a tap that launched the app is not lost: a route that comes
/// before the model is attached waits for it.
public final class UnlockBannerRouter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    public static let shared = UnlockBannerRouter()
    @MainActor private var unlocks: UnlockReviewModel?
    @MainActor private var pending: UnlockNoticeAction.Route?
    @MainActor private var panel: NSPanel?
    @MainActor private var proposals: ProposalReviewModel?
    @MainActor private var pendingProposal: ProposalNoticeAction.Route?
    @MainActor private var proposalPanel: NSPanel?

    @MainActor public func attach(_ unlocks: UnlockReviewModel) {
        self.unlocks = unlocks
        if let pending {
            self.pending = nil
            show(pending)
        }
    }

    /// F2 seam: a proposal banner's tap opens that proposal's sheet, the
    /// same way. Touch ID starts only from Allow on the sheet.
    @MainActor public func attach(_ proposals: ProposalReviewModel) {
        self.proposals = proposals
        if let pendingProposal {
            self.pendingProposal = nil
            show(pendingProposal)
        }
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        if let proposal = ProposalNoticeAction.route(
            actionID: response.actionIdentifier, id: userInfo[ProposalNoticeAction.idKey] as? String) {
            await MainActor.run { self.show(proposal) }
            return
        }
        let codeHash = userInfo[UnlockNoticeAction.codeHashKey] as? String
        guard let route = UnlockNoticeAction.route(actionID: response.actionIdentifier, codeHash: codeHash)
        else { return }
        await MainActor.run { self.show(route) }
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    @MainActor private func show(_ route: UnlockNoticeAction.Route) {
        guard let unlocks else {
            pending = route
            return
        }
        let panel = panel ?? Self.makePanel(unlocks)
        self.panel = panel
        NSApplication.shared.activate()
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        unlocks.open(codeHash: route.codeHash)
    }

    @MainActor private func show(_ route: ProposalNoticeAction.Route) {
        guard let proposals else {
            pendingProposal = route
            return
        }
        let panel = proposalPanel ?? Self.makePanel(NSHostingController(rootView: ProposalSheetView(model: proposals)))
        proposalPanel = panel
        NSApplication.shared.activate()
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        proposals.open(id: route.id)
    }

    @MainActor private static func makePanel(_ unlocks: UnlockReviewModel) -> NSPanel {
        makePanel(NSHostingController(rootView: UnlockSheetView(model: unlocks)))
    }

    @MainActor private static func makePanel(_ content: NSViewController) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 420),
            styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.title = "rv"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.contentViewController = content
        return panel
    }
}
#endif
