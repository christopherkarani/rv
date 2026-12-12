import RVDomain
import RVPresentation
import Testing

@Suite("rv doctor repair")
struct DoctorRepairTests {
    static func model(
        service state: DoctorServiceState = .running, hosts: [DoctorHostState] = []
    ) -> DoctorViewModel {
        let service = DoctorServiceView(
            state: state, protocolName: "rv.ipc.v1", serviceSemver: "1.0.0", label: "dev.rv.evaluate",
            fallback: .ready, launchAgent: .loaded)
        let rows = HookHost.setupSlotOrder.enumerated().map { index, host in
            DoctorHostView(host: host, state: index < hosts.count ? hosts[index] : .missing)
        }
        return DoctorViewModel(
            service: service, packs: DoctorPacksView(enabled: dayOnePackIDs, registry: .ready), hosts: rows,
            config: .readable)
    }

    @Test("rv not set up, or a detected host without its hook, runs rv setup")
    func setup() {
        #expect(DoctorRepair.plan(Self.model(service: .notInstalled)) == .setup)
        #expect(DoctorRepair.plan(Self.model(hosts: [.absentFile])) == .setup)
        #expect(DoctorRepair.plan(Self.model(hosts: [.wired, .broken])) == .setup)
        // Setup wins over a restart: it installs and starts rvd too.
        #expect(DoctorRepair.plan(Self.model(service: .down, hosts: [.broken])) == .setup)
        #expect(DoctorRepair.setup.command == "rv setup")
    }

    @Test("rvd down or out of step runs rv service restart")
    func restart() {
        #expect(DoctorRepair.plan(Self.model(service: .down)) == .restart)
        #expect(DoctorRepair.plan(Self.model(service: .skew)) == .restart)
        #expect(DoctorRepair.restart.command == "rv service restart")
        #expect(DoctorRepair.restart.question == "Fix it now? rv runs rv service restart [Y/n] ")
    }

    @Test("nothing to fix, an undetected host, or a host file rv doesn't own: no repair")
    func nothing() {
        #expect(DoctorRepair.plan(Self.model()) == nil)
        #expect(DoctorRepair.plan(Self.model(hosts: [.wired, .missing])) == nil)
        // setup --force would replace a file rv does not own: never asked.
        #expect(DoctorRepair.plan(Self.model(hosts: [.occupied])) == nil)
    }

    @Test("Enter, y and yes say yes; anything else and no answer say no")
    func answers() {
        for yes in ["", "y", "Y", " yes "] { #expect(DoctorRepair.accepts(yes)) }
        for no in [nil, "n", "no", "later"] as [String?] { #expect(DoctorRepair.accepts(no) == false) }
    }
}
