import Testing

@testable import RVIsolation

@Suite("Linux wall choice")
struct LinuxWallChoiceTests {
    private func facts(
        kvm: LinuxHostFacts.KVM = .absent, helper: String? = nil, architecture: String = "x86_64", abi: Int? = 7,
        socketFilter: Bool = true, namespaces: LinuxHostFacts.UserNamespaces = .available
    ) -> LinuxHostFacts {
        LinuxHostFacts(
            kvm: kvm, microVMHelper: helper, architecture: architecture, landlockABI: abi, socketFilter: socketFilter,
            kernelRelease: "6.18.0", userNamespaces: namespaces)
    }

    @Test("usable KVM with rv-microvm installed gets the micro-VM")
    func firecrackerFirst() {
        let choice = LinuxWallChoice.choose(facts(kvm: .usable, helper: "/opt/rv/rv-microvm"))
        #expect(choice.outcome == .wall(.firecracker(helper: "/opt/rv/rv-microvm")))
        #expect(choice.wallName == "firecracker")
        #expect(choice.doctorLine == "Firecracker micro-VM (KVM)")
    }

    @Test("KVM without rv-microvm falls to the cage and says what would get the micro-VM")
    func helperMissing() {
        let choice = LinuxWallChoice.choose(facts(kvm: .usable))
        #expect(choice.outcome == .wall(.agentCage(landlockABI: 7)))
        #expect(choice.passedOver == [.microVMHelperMissing])
        #expect(choice.doctorLine.hasSuffix("(reinstall rv for the micro-VM)"))
    }

    @Test("an architecture the box was never proved on gets the cage")
    func architecture() {
        let choice = LinuxWallChoice.choose(
            facts(kvm: .usable, helper: "/opt/rv/rv-microvm", architecture: "aarch64"))
        #expect(choice.outcome == .wall(.agentCage(landlockABI: 7)))
        #expect(choice.passedOver == [.architectureNotProved("aarch64")])
    }

    @Test("rv starts no VM it cannot confine", arguments: [
        (Int?.some(3), true, true, LinuxWallChoice.NoWall.landlockTooOld(abi: 3)),
        (0, true, true, .noLandlock),
        (nil, true, true, .cageHelperUnavailable),
        (7, false, true, .noSocketFilter),
        (7, true, false, .connectorBlocked),
    ])
    func unconfined(abi: Int?, socketFilter: Bool, connector: Bool, reason: LinuxWallChoice.NoWall) {
        var host = facts(kvm: .usable, helper: "/opt/rv/rv-microvm", abi: abi, socketFilter: socketFilter)
        host.connector = connector
        #expect(LinuxWallChoice.choose(host).outcome == .none(reason))
    }

    @Test("a /dev/kvm this user cannot open is named, not used")
    func kvmNotPermitted() {
        let choice = LinuxWallChoice.choose(facts(kvm: .notPermitted, helper: "/opt/rv/rv-microvm"))
        #expect(choice.outcome == .wall(.agentCage(landlockABI: 7)))
        #expect(choice.passedOver == [.kvmNotPermitted])
    }

    @Test("the cage names what each older kernel leaves open", arguments: [
        (4, [LinuxAgentCageGap.deviceIoctl]),
        (5, []),
        (6, []),
        (7, []),
        (9, []),
        (11, []),
    ])
    func cageGaps(abi: Int, gaps: [LinuxAgentCageGap]) {
        let choice = LinuxWallChoice.choose(facts(abi: abi))
        #expect(choice.outcome == .wall(.agentCage(landlockABI: abi)))
        #expect(choice.gaps == gaps)
    }

    @Test("the doctor line names the cage and what an older kernel leaves open")
    func cageLine() {
        #expect(LinuxWallChoice.choose(facts(abi: 7)).doctorLine == "agent cage (Landlock ABI 7, seccomp)")
        #expect(
            LinuxWallChoice.choose(facts(abi: 4)).doctorLine
                == "agent cage (Landlock ABI 4, seccomp); ioctl on devices is not blocked")
    }

    @Test("below the cage floor and without KVM there is no box, in one line", arguments: [
        (Int?.some(0), true, LinuxWallChoice.NoWall.noLandlock),
        (3, true, .landlockTooOld(abi: 3)),
        (7, false, .noSocketFilter),
        (nil, true, .cageHelperUnavailable),
    ])
    func noWall(abi: Int?, socketFilter: Bool, reason: LinuxWallChoice.NoWall) {
        let choice = LinuxWallChoice.choose(facts(abi: abi, socketFilter: socketFilter, namespaces: .disabled))
        #expect(choice.outcome == .none(reason))
        #expect(choice.wallName == "none")
        #expect(choice.doctorLine.hasPrefix("can't box here: "))
        #expect(choice.doctorLine.contains("agents run on the lean defaults"))
    }

    @Test("a host where the connector cannot work gets no cage")
    func connectorBlocked() {
        var blocked = facts(abi: 7)
        blocked.connector = false
        let choice = LinuxWallChoice.choose(blocked)
        #expect(choice.outcome == .none(.connectorBlocked))
        #expect(choice.doctorLine.contains("CAP_SYS_PTRACE"))
    }

    @Test("the cage is there to ask for where the VM runs too, and never for root")
    func cageOnItsOwn() {
        var host = facts(kvm: .usable, helper: "/opt/rv/rv-microvm", abi: 4)
        #expect(LinuxWallChoice.cage(host) == .success(4))
        host.root = true
        #expect(LinuxWallChoice.cage(host) == .failure(.cageAsRoot))
        // Root's VM is a machine of its own.
        #expect(LinuxWallChoice.choose(host).outcome == .wall(.firecracker(helper: "/opt/rv/rv-microvm")))
        host.kvm = .absent
        #expect(LinuxWallChoice.choose(host).outcome == .none(.cageAsRoot))
        // What the kernel lacks comes first: another account would not help.
        host.landlockABI = 3
        #expect(LinuxWallChoice.cage(host) == .failure(.landlockTooOld(abi: 3)))
    }

    @Test("a namespace wall is only mentioned until rv has one")
    func namespaceWall() {
        let old = facts(abi: 3, namespaces: .available)
        let today = LinuxWallChoice.choose(old)
        #expect(today.outcome == .none(.landlockTooOld(abi: 3)))
        #expect(today.doctorLine.contains("a namespace wall could work on this kernel, but rv does not have one yet"))
        #expect(LinuxWallChoice.choose(old, namespaceWallBuilt: true).outcome == .wall(.namespaceWall))
        let restricted = facts(abi: 3, namespaces: .restrictedByAppArmor)
        #expect(LinuxWallChoice.choose(restricted, namespaceWallBuilt: true).outcome == .none(.landlockTooOld(abi: 3)))
    }
}

@Suite("Linux host probe")
struct LinuxHostProbeTests {
    private func reads(
        files: [String: String] = [:], kvm: LinuxHostFacts.KVM = .absent, helper: String? = nil,
        report: String? = "7\n", connector: Bool = true, root: Bool = false
    ) -> LinuxHostProbe.Reads {
        LinuxHostProbe.Reads(
            file: { files[$0] }, openKVM: { kvm }, microVMHelper: { helper },
            landlockReport: { report }, connectorRuns: { connector }, runsAsRoot: { root })
    }

    @Test("the connector check is read only where the cage could run")
    func connectorCheck() {
        #expect(LinuxHostProbe.facts(reads(connector: false)).connector == false)
        #expect(LinuxHostProbe.facts(reads(connector: true)).connector == true)
        #expect(LinuxHostProbe.facts(reads(report: "3", connector: true)).connector == false)
    }

    @Test("facts from a machine like this container: no KVM, ABI 7")
    func container() {
        let facts = LinuxHostProbe.facts(reads(files: [
            "/proc/sys/kernel/osrelease": "6.18.44\n", "/proc/sys/user/max_user_namespaces": "64277\n",
        ]))
        #expect(facts == LinuxHostFacts(
            kvm: .absent, microVMHelper: nil, architecture: LinuxHostProbe.architecture, landlockABI: 7,
            socketFilter: true, kernelRelease: "6.18.44",
            userNamespaces: .available))
    }

    @Test("whether rv runs as root is read, not guessed", arguments: [false, true])
    func root(root: Bool) {
        #expect(LinuxHostProbe.facts(reads(root: root)).root == root)
    }

    @Test("the micro-VM's helper comes from beside rv")
    func microVMHelper() {
        let facts = LinuxHostProbe.facts(reads(kvm: .usable, helper: "/opt/rv/rv-microvm"))
        #expect(facts.microVMHelper == "/opt/rv/rv-microvm")
        #expect(facts.kvm == .usable)
    }

    @Test("the helper's report", arguments: [
        ("7", Optional((7, true))), ("0\n", (0, true)), ("6 no-socket-filter", (6, false)),
        ("", nil), ("abc", nil), ("7 other", nil), ("-1", nil),
    ] as [(String, (Int, Bool)?)])
    func report(text: String, expected: (Int, Bool)?) {
        let parsed = LinuxHostProbe.parseLandlockReport(text)
        #expect(parsed?.abi == expected?.0)
        #expect(parsed?.socketFilter == expected?.1)
    }

    @Test("a failed probe is not a kernel without Landlock")
    func failedProbe() {
        let facts = LinuxHostProbe.facts(reads(report: nil))
        #expect(facts.landlockABI == nil)
        #expect(LinuxWallChoice.choose(facts).outcome == .none(.cageHelperUnavailable))
    }

    @Test("user namespaces", arguments: [
        (Optional("10"), Optional<String>.none, Optional<String>.none, LinuxHostFacts.UserNamespaces.available),
        ("0", nil, nil, .disabled),
        ("10", "0", nil, .disabled),
        ("10", "1", "1", .restrictedByAppArmor),
        ("10", nil, "0", .available),
        (nil, nil, nil, .disabled),
    ])
    func namespaces(maximum: String?, clone: String?, appArmor: String?, expected: LinuxHostFacts.UserNamespaces) {
        #expect(LinuxHostProbe.userNamespaces(
            maxUserNamespaces: maximum, unprivilegedClone: clone, appArmorRestrict: appArmor) == expected)
    }

    #if os(Linux)
    @Test("the live probe reads this machine without failing")
    func live() {
        let facts = LinuxHostProbe.facts(.live())
        #expect(facts.kernelRelease?.isEmpty == false)
        _ = LinuxWallChoice.choose(facts).doctorLine
    }
    #endif
}
