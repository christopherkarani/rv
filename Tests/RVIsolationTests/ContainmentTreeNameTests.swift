import Foundation
import Testing
@testable import RVIsolation

@Suite("Containment trees name their run")
struct ContainmentTreeNameTests {
    @Test func onlyAPidAndAUUIDMakeATreeName() {
        let uuid = UUID().uuidString
        #expect(ContainmentTree.pid(inTreeName: "rv-containment-4242-\(uuid)") == 4242)
        #expect(ContainmentTree.pid(inTreeName: "rv-containment-\(uuid)") == nil)
        #expect(ContainmentTree.pid(inTreeName: "rv-containment-0-\(uuid)") == nil)
        #expect(ContainmentTree.pid(inTreeName: "rv-containment-12-notauuid") == nil)
        #expect(ContainmentTree.pid(inTreeName: "other-12-\(uuid)") == nil)
    }
}
