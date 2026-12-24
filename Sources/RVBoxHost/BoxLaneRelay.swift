#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore
import Synchronization

/// Host half of the spare relay lanes (``BoxSeatLanes``): one unix
/// listener per lane slot, bound at boot. A slot leads nowhere until a
/// joining session points it at that run's host port; each accepted
/// connection is then bridged to host `127.0.0.1:<port>`. A slot with no
/// target refuses (the guest sees a reset), and so does every slot while
/// the lanes are shut (``setOpen(_:)``, with the boot relays).
package final class BoxLaneRelay: Sendable {
    package struct Slot: Hashable, Sendable {
        package let lane: Int
        package let slot: Int
    }

    private let listeners: [Int32]
    private let paths: [String]
    private let targets = Mutex<[Slot: Int]>([:])
    private let stopped = Atomic<Bool>(false)
    private let listenerStop = ListenerStop()
    private let budget = BridgeBudget()
    private let activity: BoxActivity?
    /// Shut with the boot relays while no session runs in a VM the holder
    /// keeps warm (``BoxWarmHolder/relaysOpen``). Each slot leads only to
    /// a live session's port: a lane closes with its session.
    private let isOpen = Atomic<Bool>(true)

    private init(listeners: [Int32], paths: [String], activity: BoxActivity?) {
        self.listeners = listeners
        self.paths = paths
        self.activity = activity
    }

    /// The host and guest socket of every slot, lane by lane.
    package static func sockets(relayDirectory: String) -> [(slot: Slot, host: String, guest: String)] {
        BoxSeatLanes.slots.map { entry in
            (
                Slot(lane: entry.lane, slot: entry.slot),
                BoxSeatLanes.hostSocket(relayDirectory: relayDirectory, lane: entry.lane, slot: entry.slot),
                BoxSeatLanes.guestSocket(socketDirectory: MicroVMGuest.socketDirectory, lane: entry.lane, slot: entry.slot)
            )
        }
    }

    /// Binds every slot's listener before returning. On failure nothing is
    /// left bound.
    package static func start(relayDirectory: String, activity: BoxActivity? = nil) -> Result<BoxLaneRelay, RelayError> {
        var listeners: [Int32] = []
        var paths: [String] = []
        let all = sockets(relayDirectory: relayDirectory)
        for entry in all {
            switch HostRelay.bindListener(path: entry.host) {
            case .failure(let error):
                listeners.forEach { HostSocket.close($0) }
                paths.forEach { unlink($0) }
                return .failure(error)
            case .success(let fd):
                listeners.append(fd)
                paths.append(entry.host)
            }
        }
        let relay = BoxLaneRelay(listeners: listeners, paths: paths, activity: activity)
        for (fd, entry) in zip(listeners, all) {
            let slot = entry.slot
            Thread.detachNewThread { [relay] in relay.acceptLoop(listener: fd, slot: slot) }
        }
        return .success(relay)
    }

    /// Points `lane`'s slots at `ports`, in order; the rest lead nowhere.
    package func open(lane: Int, ports: [Int]) {
        targets.withLock { targets in
            for slot in 0..<BoxSeatLanes.portsPerLane {
                targets[Slot(lane: lane, slot: slot)] = slot < ports.count ? ports[slot] : nil
            }
        }
    }

    /// `lane` leads nowhere again. Returns the ports it led to.
    @discardableResult
    package func close(lane: Int) -> [Int] {
        targets.withLock { targets in
            (0..<BoxSeatLanes.portsPerLane).compactMap { slot in
                targets.removeValue(forKey: Slot(lane: lane, slot: slot))
            }
        }
    }

    /// Opens or shuts every slot at once, whatever it leads to.
    package func setOpen(_ value: Bool) { isOpen.store(value, ordering: .releasing) }

    package func stop() {
        guard stopped.exchange(true, ordering: .acquiringAndReleasing) == false else { return }
        targets.withLock { $0 = [:] }
        listenerStop.fire()
        paths.forEach { unlink($0) }
    }

    private func acceptLoop(listener: Int32, slot: Slot) {
        defer { HostSocket.close(listener) }
        while stopped.load(ordering: .acquiring) == false, listenerStop.waitForConnection(listener) {
            let client = accept(listener, nil, nil)
            if client < 0 { continue }
            SocketBridge.suppressSigpipe(client)
            guard isOpen.load(ordering: .acquiring), let port = targets.withLock({ $0[slot] }), budget.tryAcquire()
            else {
                HostSocket.close(client)
                continue
            }
            Thread.detachNewThread { [budget, activity] in
                if let upstream = connectLoopback(port: port) {
                    SocketBridge.bridge(client: client, upstream: upstream, activity: activity)
                } else {
                    HostSocket.close(client)
                }
                budget.release()
            }
        }
    }
}
