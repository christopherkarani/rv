import Testing

@testable import RVIsolation

@Suite("Linux wall choice")
struct LinuxWallChoiceTests {
    private func facts(
        kvm: LinuxHostFacts.KVM = .absent, firecracker: String? = nil, abi: Int? = 7, socketFilter: Bool = true,
        namespaces: LinuxHostFacts.UserNamespaces = .available
    ) -> LinuxHostFacts {
        LinuxHostFacts(
            kvm: kvm, firecracker: firecracker, landlockABI: abi, socketFilter: socketFilter,
            kernelRelease: "6.18.0", userNamespaces: namespaces)
    }

    @Test("usable KVM with Firecracker installed gets the micro-VM")
    func firecrackerFirst() {
        let choice = LinuxWallChoice.choose(facts(kvm: .usable, firecracker: "/usr/bin/firecracker"))
        #expect(choice.outcome == .wall(.firecracker(binary: "/usr/bin/firecracker")))
        #expect(choice.wallName == "firecracker")
        #expect(choice.doctorLine == "Firecracker micro-VM (KVM)")
    }

    @Test("KVM without Firecracker falls to the cage and says what would get the micro-VM")
    func firecrackerMissing() {
        let choice = LinuxWallChoice.choose(facts(kvm: .usable))
        #expect(choice.outcome == .wall(.agentCage(landlockABI: 7)))
        #expect(choice.passedOver == [.firecrackerMissing])
        #expect(choice.doctorLine.hasSuffix("KVM works; install firecracker for the micro-VM"))
    }

    @Test("a /dev/kvm this user cannot open is named, not used")
    func kvmNotPermitted() {
        let choice = LinuxWallChoice.choose(facts(kvm: .notPermitted, firecracker: "/usr/bin/firecracker"))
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
        blocked.kvm = .usable
        blocked.firecracker = "/usr/bin/firecracker"
        #expect(LinuxWallChoice.choose(blocked).outcome == .wall(.firecracker(binary: "/usr/bin/firecracker")))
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
        files: [String: String] = [:], kvm: LinuxHostFacts.KVM = .absent, executables: Set<String> = [],
        report: String? = "7\n", connector: Bool = true, path: String = "/usr/local/bin:/usr/bin"
    ) -> LinuxHostProbe.Reads {
        LinuxHostProbe.Reads(
            file: { files[$0] }, openKVM: { kvm }, isExecutable: { executables.contains($0) },
            landlockReport: { report }, connectorRuns: { connector }, path: path)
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
            kvm: .absent, firecracker: nil, landlockABI: 7, socketFilter: true, kernelRelease: "6.18.44",
            userNamespaces: .available))
    }

    @Test("Firecracker is the first executable on PATH")
    func firecracker() {
        let facts = LinuxHostProbe.facts(reads(
            kvm: .usable, executables: ["/usr/bin/firecracker", "/opt/firecracker"], path: "relative:/usr/local/bin:/usr/bin/"))
        #expect(facts.firecracker == "/usr/bin/firecracker")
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
