#if canImport(SwiftUI) && canImport(AppKit)
import Foundation
import Synchronization
import Testing
import RVGlance
@testable import RVGlanceUI
import RVDomain
import RVIPC

/// The model works out the last stop's line once and keeps it for display.
@MainActor
struct PlainModelTests {
    @Test func theLastStopGetsItsLineInTheBackground() async throws {
        let model = GlanceModel(
            state: GlanceSamples.state(.guarding), now: GlanceSamples.now, calendar: GlanceSamples.calendar,
            explainer: Echo())
        #expect(model.lastStopPlain == nil)
        model.explainLastStop()
        for _ in 0..<200 where model.lastStopPlain == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.lastStopPlain == PlainLine(text: "Would echo git reset --hard", source: .onDevice))
    }

    @Test func repeatedPublishesStartOneExplanation() async throws {
        let counter = Counting()
        let model = GlanceModel(
            state: GlanceSamples.state(.guarding), now: GlanceSamples.now, calendar: GlanceSamples.calendar,
            explainer: counter)
        for _ in 0..<5 { model.explainLastStop() }
        #expect(model.explaining.count == 1)
        for _ in 0..<200 where model.lastStopPlain == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        model.explainLastStop()
        #expect(counter.calls.withLock { $0 } == 1)
        #expect(model.explaining.isEmpty)
    }

    #if canImport(FoundationModels)
    @Test func theModelsEffectsMatchPlainEffect() throws {
        guard #available(macOS 26.0, *) else { try Test.cancel("needs macOS 26") }
        #expect(GenerableEffect.allCases.map(\.rawValue) == PlainEffect.allCases.map(\.rawValue))
    }
    #endif
}

private final class Counting: PlainExplainer, Sendable {
    let calls = Mutex(0)
    func explain(_ request: PlainRequest) async -> PlainLine {
        calls.withLock { $0 += 1 }
        try? await Task.sleep(for: .milliseconds(20))
        return PlainLine(text: "Would count", source: .onDevice)
    }
}

private struct Echo: PlainExplainer {
    func explain(_ request: PlainRequest) async -> PlainLine {
        PlainLine(text: "Would echo \(request.text)", source: .onDevice)
    }
}
#endif
