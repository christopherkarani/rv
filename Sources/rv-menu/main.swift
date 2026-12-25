#if canImport(SwiftUI) && canImport(AppKit) && canImport(XPC)
import AppKit
import Foundation
import RVDomain
import RVGlance
import RVGlanceUI
import RVIPC
import RVOperatorUI
import RVPolicy
import RVXPC
import SwiftUI
import UserNotifications

/// rv in the menu bar (K1, Glyph and Glance): the diamond and the Glance
/// popover. No Dock icon. It reads rvd's live events and the pending list;
/// it holds no key and can't loosen a rule. One thing it can answer (K2):
/// a stop's allow-once code, and an agent's loosen proposal (F2), over the
/// operator-UI channel, after a fresh Touch ID (or login password) prompt
/// for that one answer.
@main
struct RVMenuApplication: App {
    @State private var model = GlanceModel()
    @State private var unlocks = UnlockReviewModel(
        bridge: MenuUnlockBridge(), authenticator: MenuUnlockAuthenticator())
    @State private var proposals = ProposalReviewModel(
        bridge: MenuProposalBridge(), authenticator: MenuUnlockAuthenticator())

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
        // K2: the delegate is set before launch finishes, so a banner tap
        // that launched the app reaches the router.
        if UserNotificationSink.canNotify {
            UNUserNotificationCenter.current().delegate = UnlockBannerRouter.shared
        }
        // Intents get their own read-only reader and no freeze until rvd has the verb.
        GlanceIntentEnvironment.services = GlanceIntentServices(reader: GlanceReader(wire: XPCGlanceWire())) {
            currentPosture()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            GlancePopover(
                state: model.state, now: model.now, calendar: model.calendar, plain: model.lastStopPlain?.text,
                unlocks: unlocks, proposals: proposals
            ) {
                NSApplication.shared.terminate(nil)
            }
        } label: {
            GlanceMenuLabel(glyph: model.glyph, waiting: model.state.waitingCount)
                .task { startOnce() }
        }
        .menuBarExtraStyle(.window)
    }

    @MainActor
    private func startOnce() {
        guard !Self.started else { return }
        Self.started = true
        let reader = GlanceReader(wire: XPCGlanceWire())
        model.start(reader: reader, notices: UserNotificationSink()) {
            currentPosture()
        }
        let model = model
        let unlocks = unlocks
        unlocks.onAsksChanged = { asks in model.setUnlocks(asks) }
        unlocks.start()
        UnlockBannerRouter.shared.attach(unlocks)
        let proposals = proposals
        proposals.onAsksChanged = { asks in model.setProposalAsks(asks) }
        proposals.start()
        UnlockBannerRouter.shared.attach(proposals)
    }

    @MainActor private static var started = false
}

/// What config.json asks for right now, `rv observe on` included.
private func currentPosture() -> GlancePosture {
    let home = HomeDirectory.process()
    return GlancePosture(
        config: GuardConfig.read(home: home),
        observing: home.map { ObservingState.read(home: $0, pinnedByOrganization: false) })
}

/// The diamond, plus the count of waiting asks beside it.
struct GlanceMenuLabel: View {
    let glyph: GlanceGlyph
    let waiting: Int

    var body: some View {
        HStack(spacing: 2) {
            Image(nsImage: GlanceGlyphImage.make(glyph))
            if glyph == .needsYou, waiting > 0 {
                Text("\(waiting)").monospacedDigit()
            }
        }
        .accessibilityLabel(Text(waiting > 0 ? "rv: \(glyph.title), \(waiting) waiting" : "rv: \(glyph.title)"))
    }
}

/// rvd over RVXPC's client, which proves the daemon's identity on every
/// reply. The menu bar's own connection: GlanceReader decides what it may
/// ask (events and the pending list), this only carries the bytes.
struct XPCGlanceWire: GlanceWire {
    static let helloTimeoutMs = 500
    private let client = XPCEvaluateClient()

    func hello() async throws -> Bool {
        let hello = Hello(protocolName: ProtocolVersion.name, clientSemver: ProtocolVersion.serviceSemver)
        let reply = try await send(try IPCJSON.encode(hello), timeoutMs: Self.helloTimeoutMs)
        return try IPCJSON.decode(HelloAck.self, from: reply).status == .ok
    }

    func send(_ body: Data, timeoutMs: Int) async throws -> Data {
        let client = client
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { try await client.perform(body) }
            group.addTask {
                try await Task.sleep(for: .milliseconds(timeoutMs))
                throw XPCGlanceWireTimeout()
            }
            defer { group.cancelAll() }
            do {
                guard let first = try await group.next() else { throw XPCGlanceWireTimeout() }
                return first
            } catch {
                client.invalidate()
                throw error
            }
        }
    }

    func invalidate() {
        client.invalidate()
    }
}

struct XPCGlanceWireTimeout: Error {}

/// rvd's unlock review over the operator-UI XPC client: one persistent,
/// registered connection that rvd admits only for the pinned operator UI
/// running as the owner. An unpinned build is refused and shows no asks.
struct MenuUnlockBridge: UnlockBridge {
    /// One operator-UI connection and session for every review.
    static let client = XPCOperatorUIClient()
    private var client: XPCOperatorUIClient { Self.client }

    func list() async throws -> UIUnlockListDTO { try await client.unlockList() }
    func bind(codeHash: String) async throws -> UIUnlockChallengeBundleDTO {
        try await client.unlockBind(codeHash: codeHash)
    }
    func complete(_ completion: UIUnlockCompletion) async throws -> UIUnlockStatusDTO {
        do {
            return try await client.unlockComplete(completion)
        } catch XPCOperatorUIClientError.denied {
            throw UnlockFailure.refused
        }
    }
    func release(codeHash: String) async throws -> UIUnlockStatusDTO {
        try await client.unlockRelease(codeHash: codeHash)
    }
}

/// rvd's proposal review on the same connection and session, on its own
/// request key.
struct MenuProposalBridge: ProposalBridge {
    private var client: XPCOperatorUIClient { MenuUnlockBridge.client }

    func list() async throws -> UIProposalListDTO { try await client.proposalList() }
    func bind(id: ProposalID) async throws -> UIProposalChallengeBundleDTO { try await client.proposalBind(id: id) }
    func complete(_ completion: UIProposalCompletion) async throws -> UIProposalStatusDTO {
        do {
            return try await client.proposalComplete(completion)
        } catch XPCOperatorUIClientError.denied {
            throw UnlockFailure.refused
        }
    }
    func release(id: ProposalID) async throws -> UIProposalStatusDTO { try await client.proposalRelease(id: id) }
}

/// A fresh `LAContext` per answer (`OperatorAuthenticator`, reuse 0).
struct MenuUnlockAuthenticator: UnlockAuthenticator {
    private let authenticator = OperatorAuthenticator()

    func authenticate(reason: String) async -> UIAuthenticationOutcome {
        await MainActor.run { NSApplication.shared.activate() }
        return await authenticator.authenticate(reason: reason)
    }
}

#else
import Foundation

@main
struct RVMenuApplication {
    static func main() {
        FileHandle.standardError.write(Data("rv-menu requires macOS\n".utf8))
        exit(1)
    }
}
#endif
