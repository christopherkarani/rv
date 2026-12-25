import RVDomain
import RVXPC
import Synchronization
import Testing

/// The connect flow of `XPCOperatorUIClient`, without XPC.
@Suite("Registered session", .timeLimit(.minutes(3)))
struct RegisteredSessionTests {
    private struct Refused: Error {}

    @Test("everyone gets one session, only once it is registered")
    func oneRegisteredSession() async throws {
        let session = RegisteredSession<Int>()
        let opened = Mutex(0)
        let registered = Mutex<[Int]>([])
        func current() async throws -> (session: Int, registered: [Int]) {
            let live = try await session.current(
                open: { opened.withLock { $0 += 1; return $0 } },
                register: { live in
                    for _ in 0..<50 { await Task.yield() }
                    registered.withLock { $0.append(live) }
                })
            return (live, registered.withLock { $0 })
        }
        // `register` is handed the session it registers: asking `current`
        // for it would wait for itself.
        try await withThrowingTaskGroup(of: (session: Int, registered: [Int]).self) { group in
            for _ in 0..<8 { group.addTask { try await current() } }
            for try await got in group {
                #expect(got.session == 1)
                #expect(got.registered == [1])
            }
        }
        #expect(session.drop() == 1)
        #expect(session.drop() == nil)
        #expect(try await current() == (2, [1, 2]))
    }

    @Test("a session the server refuses is not kept")
    func refusedRegistration() async throws {
        let session = RegisteredSession<Int>()
        await #expect(throws: Refused.self) {
            try await session.current(open: { 1 }, register: { _ in throw Refused() })
        }
        #expect(session.drop() == nil)
        #expect(try await session.current(open: { 2 }, register: { _ in }) == 2)
    }
}
