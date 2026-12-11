import RVDomain
import RVPresentation
import RVTheme
import RVTUI
import Testing

/// `rv doctor` at a glance: one verdict, four rows, only what is wrong.
struct DoctorGlanceRendererTests {
    static func model(service: DoctorServiceState = .running, hosts: [DoctorHostView]) -> DoctorViewModel {
        DoctorViewModel(
            service: DoctorServiceView(
                state: service, protocolName: "rv.ipc.v1", serviceSemver: "1.0.0" as String?,
                label: "dev.rv.evaluate", fallback: .ready, launchAgent: .loaded),
            packs: DoctorPacksView(enabled: dayOnePackIDs, registry: .ready),
            hosts: hosts, config: .readable)
    }

    static let healthy = model(hosts: [
        DoctorHostView(host: .grok, state: .wired), DoctorHostView(host: .claude, state: .wired),
        DoctorHostView(host: .codex, state: .wired), DoctorHostView(host: .cursor, state: .wired),
        DoctorHostView(host: .pi, state: .missing),
    ])

    @Test func healthyIsOneVerdictAndThreeRows() {
        let lines = DoctorGlanceRenderer(machine: "this Mac", version: "rv 0.4.0").render(Self.healthy, palette: colorOffPalette)
        #expect(lines == [
            "rv 0.4.0",
            "✓ rv is guarding this Mac",
            "",
            "  rvd       running",
            "  Agents    4 covered · Claude, Codex, Cursor +1",
            "  Rules     files, git, disk · judge off",
            "",
            "> Everything: rv doctor --details",
        ])
    }

    @Test func aDownServiceLeadsWithItsFix() {
        let model = Self.model(service: .down, hosts: [
            DoctorHostView(host: .claude, state: .wired), DoctorHostView(host: .cursor, state: .absentFile),
        ])
        let lines = DoctorGlanceRenderer(machine: "this Mac").render(model, palette: colorOffPalette)
        #expect(lines[0] == "✕ rv isn't guarding this Mac")
        #expect(lines.contains("  ✕ rvd isn't answering  launch agent loaded"))
        #expect(lines.contains("    rv service restart"))
        #expect(lines.contains("  ✕ Cursor lost rv's hook"))
        #expect(lines.contains("    rv setup"))
    }

    @Test func agentsNotInstalledAreNeverAProblem() {
        let model = Self.model(hosts: [DoctorHostView(host: .claude, state: .wired), DoctorHostView(host: .muse, state: .missing)])
        let lines = DoctorGlanceRenderer(machine: "this machine").render(model, palette: colorOffPalette)
        #expect(lines[0] == "✓ rv is guarding this machine")
        #expect(lines.contains { $0.contains("Muse") } == false)
    }

    @Test func theTimeIsBracketed() {
        let lines = DoctorGlanceRenderer(machine: "this Mac", seconds: 0.42).render(Self.healthy, palette: colorOffPalette)
        #expect(lines[0] == "✓ rv is guarding this Mac [0.4s]")
    }
}
