#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore

extension BoxHolder {
    // MARK: Resting

    /// Wakes a resting VM and waits until it runs (ten seconds at most):
    /// every path that reaches into the guest calls this first.
    func awake() async {
        for _ in 0..<200 {
            switch rest {
            case .awake: return
            case .resting: await wake()
            case .pausing, .waking: try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// The first key, paste, resize, signal or port byte after a rest.
    /// Silent: the agent's tab just answers.
    func wake() async {
        switch rest {
        case .awake, .waking:
            return
        case .pausing:
            wakeAsked = true
            return
        case .resting:
            break
        }
        rest = .waking
        activity.disarm()
        if let machine {
            do {
                try await machine.wake()
            } catch {
                // A VM that will not resume is gone: end it as a crash would.
                report("the resting box VM did not wake (\(error)); stopping it")
                rest = .awake
                await shutdown()
                return
            }
        }
        rest = .awake
        readings = []
        writeRoster()
        scheduleReading()
    }

    func scheduleReading() {
        reader?.cancel()
        reader = Task { [weak self] in
            try? await Task.sleep(for: .seconds(BoxRest.readingSeconds))
            guard !Task.isCancelled else { return }
            await self?.read()
        }
    }

    /// One reading of the guest's programs: a line of the memory log
    /// (``BoxMemoryLog``), and the CPU that decides a rest.
    private func read() async {
        reader = nil
        guard rest == .awake, let machine, booting == nil, !sessions.isEmpty else { return }
        guard let usage = await machine.usage() else {
            scheduleReading()
            return
        }
        guard rest == .awake, self.machine === machine else { return }
        let now = activity.now
        if turnsRunning > 0 || startsUnderway > 0 {
            scheduleReading()
            return
        }
        peakAnon = max(peakAnon, usage.anonBytes)
        logMemory(usage, upSeconds: now - bootedAt)
        readings = BoxRest.kept(readings + [BoxRest.CPUReading(at: now, usedMicros: usage.cpuMicros)], now: now)
        let look = BoxRest.Look(
            agents: sessions.count, unattended: sessions.values.count { $0.waitsForPerson == false },
            awake: !restUnavailable, lastActivity: activity.last, readings: readings)
        guard BoxRest.shouldRest(look, now: now) else {
            scheduleReading()
            return
        }
        await restNow(machine)
    }

    /// Pauses the VM. A touch from here on wakes it: armed before the
    /// pause, and checked again after it for one that came meanwhile.
    func restNow(_ machine: any BoxGuestMachine) async {
        let decidedAt = activity.last
        rest = .pausing
        wakeAsked = false
        activity.arm()
        do {
            try await machine.rest()
        } catch {
            activity.disarm()
            rest = .awake
            restUnavailable = true
            report("the box VM cannot rest (\(error)); it stays awake")
            scheduleReading()
            return
        }
        rest = .resting(since: Date().timeIntervalSince1970)
        writeRoster()
        if wakeAsked || activity.last > decidedAt { await wake() }
    }

    /// Appends one reading to the memory log beside the boxes' disks.
    private func logMemory(_ usage: BoxGuestUsage, upSeconds: Double) {
        let row = BoxMemoryLog.row(
            usage, at: Date().timeIntervalSince1970, project: options.project,
            agents: core.sessions.map(\.agent), vmMiB: options.memoryMiB, upSeconds: upSeconds,
            peakAnonBytes: peakAnon)
        guard var line = try? JSONEncoder().encode(row) else { return }
        line.append(0x0a)
        BoxMemoryLogFile.append(line, to: options.layout.root.appendingPathComponent(BoxMemoryLog.fileName).path)
    }

    /// A failed first boot leaves nothing to hold: exit, and the next run
    /// starts a fresh holder.
    func stopIfUnused() async {
        if machine == nil, booting == nil, stopping == nil, sessions.isEmpty { await shutdown() }
    }
}
