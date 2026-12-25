import Testing
@testable import RVMicroVMCore

@Suite("Relay lane targets")
struct BoxLaneTargetsTests {
    @Test func aLateCloseLeavesTheNextSessionsLaneOpen() {
        var targets = BoxLaneTargets()
        // The first session left while its lane opened; the next took it.
        let first = targets.open(lane: 0, ports: [41000, 41001])
        let next = targets.open(lane: 0, ports: [42000, 41001])
        #expect(targets.close(first) == [41000], "a port the next lane leads to stays rv's")
        #expect(targets.port(lane: 0, slot: 0) == 42000 && targets.port(lane: 0, slot: 1) == 41001)
        #expect(targets.port(lane: 0, slot: 2) == nil && targets.port(lane: 1, slot: 0) == nil)
        #expect(targets.close(next) == [42000, 41001])
        #expect(targets.port(lane: 0, slot: 0) == nil)
    }
}
