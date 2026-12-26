#if os(Linux)
import Foundation
import Glibc
import RVIPC
import Synchronization

/// One end of the line between a workspace host and rvd (`HostLineMessage`),
/// after both checked who the other is. Both ends ask questions on it, so
/// one thread always reads, and anyone may send.
///
/// Every failure closes the line, and a closed line answers every question
/// with nil: there is no message a caller could mistake for a yes.
final class HostLine: Sendable {
    private typealias Asker = @Sendable (HostLineMessage.Body?) -> Void

    private struct State {
        var isOpen = true
        var lastQuestion: UInt64 = 0
        var askers: [UInt64: Asker] = [:]
    }

    private let socket: Int32
    private let waitsToSend: Bool
    private let state = Mutex(State())
    /// Held while a frame goes out, so frames never mix, and while the
    /// socket is shut, so it is still this line's.
    private let sending = Mutex(())

    /// `waitsToSend` false drops the line rather than wait for a peer that
    /// doesn't read: rvd sends from threads it shares with every hook.
    init(socket: Int32, waitsToSend: Bool) {
        self.socket = socket
        self.waitsToSend = waitsToSend
    }

    var isOpen: Bool { state.withLock { $0.isOpen } }

    /// Reads until the other end hangs up or sends what isn't a message.
    /// Nothing uses the socket once this returns: the caller closes it.
    func run(question: (HostLineMessage) -> Void) {
        while let body = try? UnixFrameIO.readFrame(fd: socket),
            let message = try? IPCJSON.decode(HostLineMessage.self, from: body)
        {
            if message.body.isQuestion {
                question(message)
            } else {
                asker(message.id)?(message.body)
            }
        }
        let left = state.withLock { state in
            defer { state.askers = [:] }
            state.isOpen = false
            return Array(state.askers.values)
        }
        sending.withLock { _ in }
        for asker in left { asker(nil) }
    }

    /// Ends the line from this side; `run` then returns.
    func hangUp() {
        sending.withLock { _ in
            if isOpen { _ = shutdown(socket, Int32(SHUT_RDWR)) }
        }
    }

    /// False: it did not go out, and nobody will answer it. A frame cut off
    /// halfway leaves nothing readable after it, so that ends the line; one
    /// too large to send was never begun.
    @discardableResult
    func send(_ message: HostLineMessage) -> Bool {
        guard let body = try? IPCJSON.encode(message), body.count <= FrameCodec.maxBodyBytes else { return false }
        let sent = sending.withLock { _ in
            isOpen && (try? UnixFrameIO.writeFrame(fd: socket, body: body, waits: waitsToSend)) != nil
        }
        if sent == false { hangUp() }
        return sent
    }

    /// The answer, or nil when none came in `limit`. Waits without holding
    /// the caller's thread.
    func ask(_ question: HostLineMessage.Body, within limit: DispatchTimeInterval) async -> HostLineMessage.Body? {
        await withCheckedContinuation { continuation in
            let id = ask(question) { continuation.resume(returning: $0) }
            DispatchQueue.global().asyncAfter(deadline: .now() + limit) { [weak self] in
                guard let id else { return }
                self?.asker(id)?(nil)
            }
        }
    }

    /// The same, holding the caller's thread.
    func waitFor(_ question: HostLineMessage.Body, within limit: DispatchTimeInterval) -> HostLineMessage.Body? {
        let answer = Mutex<HostLineMessage.Body?>(nil)
        let answered = DispatchSemaphore(value: 0)
        let id = ask(question) { body in
            answer.withLock { $0 = body }
            answered.signal()
        }
        if answered.wait(timeout: .now() + limit) != .success, let id { asker(id)?(nil) }
        return answer.withLock { $0 }
    }

    /// Calls `asker` exactly once, whatever happens first: the answer, the
    /// end of the line or a caller that stops waiting. Each of them takes it
    /// from `askers` to call it. Nil: the line was closed already.
    private func ask(_ question: HostLineMessage.Body, _ asker: @escaping Asker) -> UInt64? {
        let id = state.withLock { state -> UInt64? in
            guard state.isOpen else { return nil }
            state.lastQuestion += 1
            state.askers[state.lastQuestion] = asker
            return state.lastQuestion
        }
        guard let id else {
            asker(nil)
            return nil
        }
        if send(HostLineMessage(id: id, body: question)) == false { self.asker(id)?(nil) }
        return id
    }

    private func asker(_ id: UInt64) -> Asker? {
        state.withLock { $0.askers.removeValue(forKey: id) }
    }
}
#endif
