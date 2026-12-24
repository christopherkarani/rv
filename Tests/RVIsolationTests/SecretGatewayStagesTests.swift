import Dispatch
import Testing
@testable import RVIsolation
@testable import RVSecrets

@Suite("Secret gateway stages")
struct SecretGatewayStagesTests {
    private func free(_ pool: DispatchSemaphore) -> Bool {
        guard pool.wait(timeout: .now()) == .success else { return false }
        pool.signal()
        return true
    }

    @Test func aSlotIsGivenBackOnceWhenItEnds() {
        let pool = DispatchSemaphore(value: 1)
        do {
            guard let slot = GatewaySlot(of: pool) else {
                Issue.record("a free pool gave no slot")
                return
            }
            #expect(free(pool) == false)
            _ = consume slot
        }
        #expect(free(pool))
        #expect(pool.wait(timeout: .now()) == .success)
        // One signal, not two.
        #expect(free(pool) == false)
        pool.signal()
    }

    @Test func aMovedSlotHoldsOnlyTheNewPool() {
        let outside = DispatchSemaphore(value: 1), inside = DispatchSemaphore(value: 1)
        do {
            guard var slot = GatewaySlot(of: outside) else {
                Issue.record("a free pool gave no slot")
                return
            }
            let moved = slot.move(to: inside)
            #expect(moved)
            #expect(free(outside))
            #expect(free(inside) == false)
            // Nothing free there: the slot it has stays taken.
            let again = slot.move(to: inside)
            #expect(again == false)
            #expect(free(inside) == false)
        }
        #expect(free(inside))
        #expect(free(outside))
    }
}
