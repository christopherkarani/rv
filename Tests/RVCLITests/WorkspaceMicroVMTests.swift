import ArgumentParser
import RVIsolation
import Testing
@testable import RVCLI

@Test func workspaceRunParsesMicroVMOptionsSeparatelyFromCommand() throws {
    let parsed = try WorkspaceRun.parse([
        "--microvm", "alpine:3.20", "--cpus", "2", "--memory-mib", "1024",
        "--", "/bin/sh", "-c", "uname -a",
    ])
    #expect(parsed.microvm == "alpine:3.20")
    #expect(parsed.cpus == 2)
    #expect(parsed.memoryMib == 1024)
    #expect(parsed.command.drop(while: { $0 == "--" }) == ["/bin/sh", "-c", "uname -a"])
    let options = try WorkspaceMicroVM.options(image: parsed.microvm, macOSImage: parsed.macvm, cpus: parsed.cpus, memoryMiB: parsed.memoryMib, onLinux: false)
    #expect(options == MicroVMLaunchOptions(image: "alpine:3.20", cpus: 2, memoryMiB: 1024))
}

@Test func microVMOptionsAreOptionalAndValidated() throws {
    #expect(try WorkspaceMicroVM.options(image: nil, macOSImage: nil, cpus: nil, memoryMiB: nil, onLinux: false) == nil)
    #expect(throws: ValidationError.self) { try WorkspaceMicroVM.options(image: nil, macOSImage: nil, cpus: 2, memoryMiB: nil, onLinux: false) }
    #expect(throws: ValidationError.self) { try WorkspaceMicroVM.options(image: nil, macOSImage: nil, cpus: nil, memoryMiB: 512, onLinux: false) }
    #expect(throws: ValidationError.self) { try WorkspaceMicroVM.options(image: "alpine", macOSImage: nil, cpus: 0, memoryMiB: nil, onLinux: false) }
    #expect(throws: ValidationError.self) { try WorkspaceMicroVM.options(image: "alpine", macOSImage: nil, cpus: nil, memoryMiB: 64, onLinux: false) }
    #expect(throws: ValidationError.self) { try WorkspaceMicroVM.options(image: "--root=/x", macOSImage: nil, cpus: nil, memoryMiB: nil, onLinux: false) }
}

/// Without a VM no helper of rv's speaks on the run's stream, so nothing the
/// agent prints is read as one's.
@Test func onlyAVMsHelperIsHeard() throws {
    var heard: [String] = []
    let vm = MicroVMLaunchOptions(image: "alpine:3.20")
    withoutActuallyEscaping({ heard.append($0) }) { hear in
        #expect(WorkspaceMicroVM.notes(of: nil, to: hear) == nil)
        WorkspaceMicroVM.notes(of: vm, to: hear)?("a line")
    }
    #expect(heard == ["a line"])
}

/// On Linux every command runs in the project's box, from rv's own image:
/// no flag means that image, and no other image or Mac is accepted.
@Test func onLinuxEveryCommandHasRvsOwnImage() throws {
    let own = BoxAgentImage.current.reference
    func options(_ image: String? = nil, mac: String? = nil, cpus: Int? = nil) throws -> MicroVMLaunchOptions? {
        try WorkspaceMicroVM.options(image: image, macOSImage: mac, cpus: cpus, memoryMiB: nil, onLinux: true)
    }
    #expect(try options() == MicroVMLaunchOptions(image: own))
    #expect(try options(own) == MicroVMLaunchOptions(image: own))
    #expect(try options(cpus: 2) == MicroVMLaunchOptions(image: own, cpus: 2))
    #expect(throws: ValidationError.self) { try options("alpine:3.20") }
    #expect(throws: ValidationError.self) { try options(mac: "dev") }
    #expect(throws: ValidationError.self) { try options(cpus: 0) }
}

@Test func microVMHelperInvocationsNameTheImage() {
    #expect(WorkspaceMicroVM.statusArguments(image: "alpine") == ["status", "--image", "alpine"])
    #expect(WorkspaceMicroVM.prepareArguments(image: "alpine") == ["prepare", "--image", "alpine"])
}

@Test func workspaceRunParsesMacOSGuestOptions() throws {
    let parsed = try WorkspaceRun.parse(["--macvm", "dev", "--memory-mib", "8192", "--", "/usr/bin/swift", "build"])
    #expect(parsed.macvm == "dev")
    let options = try WorkspaceMicroVM.options(image: parsed.microvm, macOSImage: parsed.macvm, cpus: parsed.cpus, memoryMiB: parsed.memoryMib, onLinux: false)
    #expect(options == MicroVMLaunchOptions(image: "dev", guest: .macOS, memoryMiB: 8192))
}

@Test func macOSGuestOptionsAreValidatedAndExclusive() {
    #expect(throws: ValidationError.self) { try WorkspaceMicroVM.options(image: "alpine", macOSImage: "dev", cpus: nil, memoryMiB: nil, onLinux: false) }
    #expect(throws: ValidationError.self) { try WorkspaceMicroVM.options(image: nil, macOSImage: "Dev", cpus: nil, memoryMiB: nil, onLinux: false) }
    #expect(throws: ValidationError.self) { try WorkspaceMicroVM.options(image: nil, macOSImage: "dev", cpus: nil, memoryMiB: 2048, onLinux: false) }
}

@Test func macOSGuestsAreNeverPreparedImplicitly() {
    let options = MicroVMLaunchOptions(image: "dev", guest: .macOS)!
    #expect(WorkspaceMicroVM.prepareInstruction(options) == "rv-macvm prepare --image dev")
    #expect(WorkspaceMicroVM.preparesImplicitly(options) == false)
    #expect(WorkspaceMicroVM.preparesImplicitly(MicroVMLaunchOptions(image: "alpine")!))
}

/// The host knows only that the box never checked in; the reason its own
/// helper left is said with it, with nothing in it a terminal would act on.
@Test func aCommandWhoseBoxNeverStartedSaysWhy() {
    #expect(WorkspaceMicroVM.neverStartedText(reason: nil) == "the box didn't get going in time; run the command again")
    let said = WorkspaceMicroVM.neverStartedText(reason: "the box's last VM did not stop in time\u{1B}[2J")
    #expect(said.hasPrefix("the box stopped while it was starting: the box's last VM did not stop in time"))
    #expect(said.hasSuffix("; run the command again"))
    #expect(said.contains("\u{1B}") == false)
}
