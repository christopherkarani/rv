import RVDomain
import RVPresentation
import Testing

/// rv doctor's speed check: how 20 timed hook calls read, and what the
/// hook miss notes say.
struct DoctorSpeedTests {
    @Test func aFastRvdIsNotSlow() {
        let timing = DoctorSpeedTiming(answeredMs: Array(repeating: 9, count: 19) + [31], sent: 20)
        #expect(timing.medianMs == 9)
        #expect(timing.slowestMs == 31)
        #expect(timing.isSlow == false)
        #expect(timing.underMs == 50)
        #expect(timing.answeredLine == "20 of 20 answered under 50 ms")
    }

    @Test func aMedianOverAQuarterSecondIsSlow() {
        #expect(DoctorSpeedTiming(answeredMs: Array(repeating: 251, count: 20), sent: 20).isSlow)
        #expect(DoctorSpeedTiming(answeredMs: Array(repeating: 250, count: 20), sent: 20).isSlow == false)
    }

    @Test func oneCallNearTheHookBudgetIsSlow() {
        let near = DoctorSpeedTiming(answeredMs: Array(repeating: 8, count: 19) + [6_000], sent: 20)
        #expect(near.medianMs == 8)
        #expect(near.isSlow)
        let under = DoctorSpeedTiming(answeredMs: Array(repeating: 8, count: 19) + [5_999], sent: 20)
        #expect(under.isSlow == false)
        #expect(DoctorSpeedTiming.nearBudgetMs == 6_000)
    }

    @Test func anUnansweredCallIsSlow() {
        let timing = DoctorSpeedTiming(answeredMs: [9, 9], sent: 3)
        #expect(timing.unanswered == 1)
        #expect(timing.isSlow)
        #expect(DoctorSpeedTiming(answeredMs: [], sent: 0).isSlow == false)
        #expect(DoctorSpeedTiming(answeredMs: [], sent: 4).medianMs == nil)
    }

    @Test func theRowSaysHowFastOrWhatItCost() {
        let fast = DoctorSpeedView(timing: DoctorSpeedTiming(answeredMs: [9, 8, 10], sent: 3))
        #expect(fast.rowDetail == "answers in 9 ms")
        let misses = (0..<3).map { DoctorMiss(time: "14:4\($0)", kind: .slow, waitedMs: 8_000 + $0) }
        let slow = DoctorSpeedView(timing: DoctorSpeedTiming(answeredMs: [400, 410, 7_000], sent: 3), missesToday: misses)
        #expect(slow.rowDetail == "3 agent commands stopped today")
        let slowQuiet = DoctorSpeedView(timing: DoctorSpeedTiming(answeredMs: [400, 410, 7_000], sent: 3))
        #expect(slowQuiet.rowDetail == "answers in 410 ms, slowest 7.0s")
        #expect(DoctorSpeedView(timing: nil).rowDetail == nil)
    }

    @Test func missesTodayNameTheTimesAndTheSlowest() {
        let misses = [
            DoctorMiss(time: "14:40", kind: .slow, waitedMs: 8_012),
            DoctorMiss(time: "14:41", kind: .slow, waitedMs: 8_400),
            DoctorMiss(time: "14:52", kind: .slow, waitedMs: 8_003),
            DoctorMiss(time: "15:10", kind: .down),
        ]
        let view = DoctorSpeedView(
            timing: DoctorSpeedTiming(answeredMs: [9], sent: 1), missesToday: misses, recentMiss: true)
        let findings = view.findings
        #expect(findings.map(\.what) == ["rvd missed 4 agent commands today, so they were stopped"])
        #expect(findings[0].body == ["3 too slow, 1 not running · last at 15:10"])
        #expect(findings.allSatisfy { $0.fail })
        #expect(view.isHealthy == false)
        // Fast now: the misses are said, but restarting rvd fixes nothing.
        #expect(view.repair == nil)
        // Hours ago and fast now: shown, but it needs no one.
        let old = DoctorSpeedView(timing: DoctorSpeedTiming(answeredMs: [9], sent: 1), missesToday: misses)
        #expect(old.findings.isEmpty)
        #expect(old.isHealthy)
        #expect(old.repair == nil)
    }

    @Test func aSlowTimingIsAFindingAndARestart() {
        let view = DoctorSpeedView(timing: DoctorSpeedTiming(answeredMs: Array(repeating: 300, count: 20), sent: 20))
        #expect(view.findings.map(\.id) == ["rvd-slow"])
        #expect(view.findings[0].body == ["20 of 20 answered under 500 ms · middle 300 ms, slowest 300 ms · hooks wait 8.0s"])
        #expect(view.repair == .restart)
        #expect(DoctorSpeedRepair.restart.action == "Restart rvd")
    }

    @Test func twoRvdsStopTheOneThatDoesNotAnswer() {
        let two = DoctorRvdInstances(pids: [977, 412], servingPid: 412)
        #expect(two.needsFix)
        #expect(two.toStop == [977])
        let view = DoctorSpeedView(timing: DoctorSpeedTiming(answeredMs: [9], sent: 1), instances: two)
        #expect(view.repair == .cleanup(stop: [977], socket: nil))
        #expect(view.findings.map(\.what) == ["Two rvds are running"])
        #expect(view.findings[0].body == ["pids 412, 977. Hooks may reach one that isn't answering."])
        #expect(DoctorSpeedRepair.cleanup(stop: [977], socket: nil).action == "Stop the extra rvd and restart rvd")
    }

    @Test func aStaleSocketStopsEveryRvdAndIsRemoved() {
        let stale = DoctorRvdInstances(pids: [412], staleSocket: "/run/user/501/rv/evaluate.sock")
        #expect(stale.toStop == [412])
        let view = DoctorSpeedView(timing: nil, instances: stale)
        #expect(view.repair == .cleanup(stop: [412], socket: "/run/user/501/rv/evaluate.sock"))
        #expect(view.findings.map(\.what) == ["rvd's socket is stale"])
        #expect(DoctorSpeedRepair.cleanup(stop: [412], socket: "/s").action
            == "Stop the extra rvd, remove the stale socket and restart rvd")
        #expect(DoctorSpeedRepair.cleanup(stop: [], socket: "/s").action == "Remove the stale socket and restart rvd")
        // One rvd, serving: nothing to fix.
        #expect(DoctorRvdInstances(pids: [412], servingPid: 412).needsFix == false)
        #expect(DoctorRvdInstances(pids: [412]).toStop.isEmpty)
    }

    @Test func durationsReadAsPeopleSayThem() {
        #expect(DoctorSpeedWords.duration(ms: 9) == "9 ms")
        #expect(DoctorSpeedWords.duration(ms: 6_049) == "6.0s")
        #expect(DoctorSpeedWords.duration(ms: 14_400) == "14s")
        #expect(DoctorSpeedWords.times(["1", "2", "3", "4", "5", "6", "7"]) == "1, 2, 3, 4, 5 +2 more")
    }

    @Test func aSpeedRepairJoinsThePlanButNeverDoublesARestart() {
        var model = DoctorViewModel(
            service: DoctorServiceView(
                state: .running, protocolName: "rv.ipc.v1", serviceSemver: "1.0.0" as String?,
                label: "dev.rv.evaluate", fallback: .ready, launchAgent: .loaded),
            packs: DoctorPacksView(enabled: dayOnePackIDs, registry: .ready), hosts: [], config: .readable)
        // Healthy until the timing, so the timing alone fails it.
        #expect(model.isHealthy)
        model.speed = DoctorSpeedView(timing: DoctorSpeedTiming(answeredMs: [900], sent: 1))
        #expect(model.isHealthy == false)
        let plan = DoctorRepairPlan.plan(model)
        #expect(plan?.speed == .restart)
        #expect(plan?.items == ["Restart rvd"])
        model.service.state = .down
        #expect(DoctorRepairPlan.plan(model)?.speed == nil)
        #expect(DoctorRepairPlan.plan(model)?.service == .restart)
        // A down rvd that left its socket: the cleanup's own restart is the only one.
        model.speed = DoctorSpeedView(timing: nil, instances: DoctorRvdInstances(pids: [], staleSocket: "/s"))
        let cleanup = DoctorRepairPlan.plan(model)
        #expect(cleanup?.service == nil)
        #expect(cleanup?.speed == .cleanup(stop: [], socket: "/s"))
        #expect(cleanup?.items == ["Remove the stale socket and restart rvd"])
    }

    @Test func anAgentGetsTheSpeedFindingsButNoFix() {
        var model = DoctorViewModel(
            service: DoctorServiceView(
                state: .running, protocolName: "rv.ipc.v1", serviceSemver: "1.0.0" as String?,
                label: "dev.rv.evaluate", fallback: .ready, launchAgent: .loaded),
            packs: DoctorPacksView(enabled: dayOnePackIDs, registry: .ready), hosts: [], config: .readable)
        model.speed = DoctorSpeedView(
            timing: DoctorSpeedTiming(answeredMs: [900], sent: 1),
            instances: DoctorRvdInstances(pids: [1, 2], servingPid: 1))
        let problems = doctorRobotPayload(from: model).problems ?? []
        #expect(problems.map(\.id) == ["rvd-two", "rvd-slow"])
        #expect(problems.allSatisfy { $0.fix.hasPrefix("at a terminal, rv doctor") })
        #expect(problems.first?.summary == "Two rvds are running: pids 1, 2. Hooks may reach one that isn't answering.")
    }
}
