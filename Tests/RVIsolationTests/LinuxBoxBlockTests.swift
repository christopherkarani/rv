import RVDomain
import Testing

@testable import RVIsolation

/// Why a Linux machine starts no box, and what would change that.
@Suite("A Linux machine that can't run a box says why")
struct LinuxBoxBlockTests {
    private static func facts(
        kvm: LinuxHostFacts.KVM = .usable, helper: String? = "/opt/rv/rv-microvm", architecture: String = "x86_64",
        abi: Int? = 7
    ) -> LinuxHostFacts {
        LinuxHostFacts(
            kvm: kvm, microVMHelper: helper, architecture: architecture, landlockABI: abi, socketFilter: true,
            kernelRelease: "6.18.0", userNamespaces: .available)
    }

    @Test("nothing is in the way where the VM runs")
    func open() {
        #expect(LinuxBoxBlock(Self.facts()) == nil)
    }

    @Test("the first thing to put right comes first", arguments: [
        (facts(kvm: .absent), LinuxBoxBlock.noKVM),
        // No KVM and an old kernel too: a newer kernel would not help here.
        (facts(kvm: .absent, abi: 3), .noKVM),
        (facts(kvm: .notPermitted), .kvmNotPermitted),
        (facts(kvm: .notPermitted, abi: 3), .kvmNotPermitted),
        (facts(helper: nil), .helperMissing),
        (facts(architecture: "aarch64"), .architecture("aarch64")),
        (facts(abi: 3), .limits(.landlockTooOld(abi: 3))),
        (facts(abi: nil), .limits(.cageHelperUnavailable)),
    ])
    func blocks(facts: LinuxHostFacts, block: LinuxBoxBlock) {
        #expect(LinuxBoxBlock(facts) == block)
    }

    @Test("the reason ends a sentence that begins with it, and the fix is one step", arguments: [
        LinuxBoxBlock.noKVM, .kvmNotPermitted, .helperMissing, .architecture("aarch64"), .limits(.landlockTooOld(abi: 3)),
    ])
    func words(block: LinuxBoxBlock) {
        for text in [block.reason, block.fix ?? "none"] {
            #expect(text.isEmpty == false && text.hasSuffix(".") == false && text.contains("\n") == false, "\(text)")
            #expect(text.contains("Mac") == false && text.contains("cage") == false, "\(text)")
        }
    }

    @Test("a person who may not open /dev/kvm is told how to")
    func group() {
        #expect(LinuxBoxBlock.kvmNotPermitted.fix == "sudo usermod -aG kvm $USER, then log out and in again")
    }
}
