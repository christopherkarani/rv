import RVDomain
import Testing
@testable import RVService
import Foundation

/// `PostureRoute.of` over every input combination, with the tier spelled
/// out per row (spec-architecture-posture-route-disposition, section 4).
/// The shell observe tiers need an effective observe; lean needs enforce
/// both configured and effective; configured enforce with an effective
/// observe cannot happen and reads as the enforce side.
@Suite("Posture route")
struct PostureRouteTests {
    struct Row: Sendable, CustomTestStringConvertible {
        let configured: GuardMode
        let effective: GuardMode
        let door: DoorKind
        let judgeEnabled: Bool
        let judgeShadow: Bool
        let stops: StopList
        let route: PostureRoute

        init(
            _ configured: GuardMode, _ effective: GuardMode, _ door: DoorKind,
            judge: Bool, shadow: Bool, _ stops: StopList, _ route: PostureRoute
        ) {
            self.configured = configured
            self.effective = effective
            self.door = door
            self.judgeEnabled = judge
            self.judgeShadow = shadow
            self.stops = stops
            self.route = route
        }

        var testDescription: String {
            "\(configured)/\(effective) \(door) judge:\(judgeEnabled) shadow:\(judgeShadow) \(stops) → \(route)"
        }
    }

    static let table: [Row] = [
        Row(.observe, .observe, .file, judge: false, shadow: false, .lean, .fileObserve),
        Row(.observe, .observe, .file, judge: false, shadow: false, .full, .fileObserve),
        Row(.observe, .observe, .file, judge: false, shadow: true, .lean, .fileObserve),
        Row(.observe, .observe, .file, judge: false, shadow: true, .full, .fileObserve),
        Row(.observe, .observe, .file, judge: true, shadow: false, .lean, .fileObserve),
        Row(.observe, .observe, .file, judge: true, shadow: false, .full, .fileObserve),
        Row(.observe, .observe, .file, judge: true, shadow: true, .lean, .fileObserve),
        Row(.observe, .observe, .file, judge: true, shadow: true, .full, .fileObserve),
        Row(.observe, .observe, .shell, judge: false, shadow: false, .lean, .shellObservePacksOnly),
        Row(.observe, .observe, .shell, judge: false, shadow: false, .full, .shellObservePacksOnly),
        Row(.observe, .observe, .shell, judge: false, shadow: true, .lean, .shellObservePacksOnly),
        Row(.observe, .observe, .shell, judge: false, shadow: true, .full, .shellObservePacksOnly),
        Row(.observe, .observe, .shell, judge: true, shadow: false, .lean, .shellObserveJudge),
        Row(.observe, .observe, .shell, judge: true, shadow: false, .full, .shellObserveJudge),
        Row(.observe, .observe, .shell, judge: true, shadow: true, .lean, .shellObserveShadow),
        Row(.observe, .observe, .shell, judge: true, shadow: true, .full, .shellObserveShadow),
        Row(.observe, .enforce, .file, judge: false, shadow: false, .lean, .fileEnforce),
        Row(.observe, .enforce, .file, judge: false, shadow: false, .full, .fileEnforce),
        Row(.observe, .enforce, .file, judge: false, shadow: true, .lean, .fileEnforce),
        Row(.observe, .enforce, .file, judge: false, shadow: true, .full, .fileEnforce),
        Row(.observe, .enforce, .file, judge: true, shadow: false, .lean, .fileEnforce),
        Row(.observe, .enforce, .file, judge: true, shadow: false, .full, .fileEnforce),
        Row(.observe, .enforce, .file, judge: true, shadow: true, .lean, .fileEnforce),
        Row(.observe, .enforce, .file, judge: true, shadow: true, .full, .fileEnforce),
        Row(.observe, .enforce, .shell, judge: false, shadow: false, .lean, .shellEnforce),
        Row(.observe, .enforce, .shell, judge: false, shadow: false, .full, .shellEnforce),
        Row(.observe, .enforce, .shell, judge: false, shadow: true, .lean, .shellEnforce),
        Row(.observe, .enforce, .shell, judge: false, shadow: true, .full, .shellEnforce),
        Row(.observe, .enforce, .shell, judge: true, shadow: false, .lean, .shellEnforce),
        Row(.observe, .enforce, .shell, judge: true, shadow: false, .full, .shellEnforce),
        Row(.observe, .enforce, .shell, judge: true, shadow: true, .lean, .shellEnforce),
        Row(.observe, .enforce, .shell, judge: true, shadow: true, .full, .shellEnforce),
        Row(.enforce, .observe, .file, judge: false, shadow: false, .lean, .fileEnforce),
        Row(.enforce, .observe, .file, judge: false, shadow: false, .full, .fileEnforce),
        Row(.enforce, .observe, .file, judge: false, shadow: true, .lean, .fileEnforce),
        Row(.enforce, .observe, .file, judge: false, shadow: true, .full, .fileEnforce),
        Row(.enforce, .observe, .file, judge: true, shadow: false, .lean, .fileEnforce),
        Row(.enforce, .observe, .file, judge: true, shadow: false, .full, .fileEnforce),
        Row(.enforce, .observe, .file, judge: true, shadow: true, .lean, .fileEnforce),
        Row(.enforce, .observe, .file, judge: true, shadow: true, .full, .fileEnforce),
        Row(.enforce, .observe, .shell, judge: false, shadow: false, .lean, .shellEnforce),
        Row(.enforce, .observe, .shell, judge: false, shadow: false, .full, .shellEnforce),
        Row(.enforce, .observe, .shell, judge: false, shadow: true, .lean, .shellEnforce),
        Row(.enforce, .observe, .shell, judge: false, shadow: true, .full, .shellEnforce),
        Row(.enforce, .observe, .shell, judge: true, shadow: false, .lean, .shellEnforce),
        Row(.enforce, .observe, .shell, judge: true, shadow: false, .full, .shellEnforce),
        Row(.enforce, .observe, .shell, judge: true, shadow: true, .lean, .shellEnforce),
        Row(.enforce, .observe, .shell, judge: true, shadow: true, .full, .shellEnforce),
        Row(.enforce, .enforce, .file, judge: false, shadow: false, .lean, .fileEnforce),
        Row(.enforce, .enforce, .file, judge: false, shadow: false, .full, .fileEnforce),
        Row(.enforce, .enforce, .file, judge: false, shadow: true, .lean, .fileEnforce),
        Row(.enforce, .enforce, .file, judge: false, shadow: true, .full, .fileEnforce),
        Row(.enforce, .enforce, .file, judge: true, shadow: false, .lean, .fileEnforce),
        Row(.enforce, .enforce, .file, judge: true, shadow: false, .full, .fileEnforce),
        Row(.enforce, .enforce, .file, judge: true, shadow: true, .lean, .fileEnforce),
        Row(.enforce, .enforce, .file, judge: true, shadow: true, .full, .fileEnforce),
        Row(.enforce, .enforce, .shell, judge: false, shadow: false, .lean, .shellLeanCandidate),
        Row(.enforce, .enforce, .shell, judge: false, shadow: false, .full, .shellEnforce),
        Row(.enforce, .enforce, .shell, judge: false, shadow: true, .lean, .shellLeanCandidate),
        Row(.enforce, .enforce, .shell, judge: false, shadow: true, .full, .shellEnforce),
        Row(.enforce, .enforce, .shell, judge: true, shadow: false, .lean, .shellLeanCandidate),
        Row(.enforce, .enforce, .shell, judge: true, shadow: false, .full, .shellEnforce),
        Row(.enforce, .enforce, .shell, judge: true, shadow: true, .lean, .shellLeanCandidate),
        Row(.enforce, .enforce, .shell, judge: true, shadow: true, .full, .shellEnforce),
    ]

    @Test("every input combination routes to its tier", arguments: table)
    func route(_ row: Row) {
        #expect(
            PostureRoute.of(
                configured: row.configured, effective: row.effective, door: row.door,
                judgeEnabled: row.judgeEnabled, judgeShadow: row.judgeShadow, stops: row.stops
            ) == row.route
        )
    }

    @Test("the table covers all 64 combinations once")
    func tableIsExhaustive() {
        let keys = Set(Self.table.map(\.testDescription).map { $0.components(separatedBy: " → ")[0] })
        #expect(Self.table.count == 64)
        #expect(keys.count == 64)
    }
}
