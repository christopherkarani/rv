import Foundation
import Glibc
import RVBoxHost
import RVMicroVMCore
import Synchronization

// What rv does in a new box before an agent runs in it, as root and
// through the same channel as every other command.

extension FirecrackerBox {
    /// Folders on the scratch disk only root can enter (`rv-guest-init`).
    private static let sourceStage = "/rv/stage/source"
    private static let homeStage = "/rv/stage/home"

    /// `sh -c script name <seconds> [<add-on's device> <where> ...]`, with
    /// the boot plan on its stdin: the clock, the plan, the folders the
    /// project and the home files arrive in, and the add-ons.
    private static let prepareScript = """
        set -eu
        umask 022
        date -s "@$1" >/dev/null
        shift
        mkdir -p /run/rv/box /run/rv/source /run/rv/home-stage /rv/stage/source /rv/stage/home
        cat > /run/rv/box/plan
        mount --bind /rv/stage/source /run/rv/source
        mount --bind /rv/stage/home /run/rv/home-stage
        mount -o remount,bind,ro /run/rv/home-stage
        while [ $# -ge 2 ]; do
            mkdir -p "$2"
            mount -t erofs -o ro,noatime "$1" "$2"
            shift 2
        done
        """

    /// Unpacks a tar stream into a new folder, for root alone.
    private static let unpackScript = #"mkdir -p "$1" && exec tar -x -p --no-same-owner -f - -C "$1""#

    /// `sh -c script name <file> <bytes>`, with the file on its stdin:
    /// a tool of rv's that only root can change, whole or not at all. An
    /// agent may be running the one it replaces.
    private static let toolScript = """
        set -eu
        umask 022
        new="$1.$$"
        trap 'rm -f "$new"' EXIT
        cat > "$new"
        [ "$(wc -c < "$new")" -eq "$2" ]
        chmod 755 "$new"
        mv -f "$new" "$1"
        """

    /// Everything between the VM's start and the first agent. Returns the
    /// lines worth telling the owner.
    func setUp(source: TreeArchive, addons: [String], settles: Bool) async throws -> [String] {
        let devices = addons.enumerated().flatMap { index, mount in [Self.addonDevice(index), mount] }
        let prepared = try await asRoot(
            "rv-prepare", ["/bin/sh", "-c", Self.prepareScript, "rv-prepare", Self.now] + devices,
            input: Self.one(Data(plan.planText.utf8)))
        guard prepared.status == 0 else { throw Self.failure("cannot prepare the box", prepared) }
        if settles { try await mountProject() }
        try await unpack(source, into: Self.sourceStage)
        // Nothing but this ever runs with the plan's mounts and chowns to do.
        let setup = try await asRoot(
            "rv-box-init", settles ? BoxLandedSettle.initArguments(plan.initArguments) : plan.initArguments,
            environment: ["RV_BOX_USER=\(plan.user)"])
        guard setup.status == 0 else {
            if let line = BoxGuestInitOutput.outdatedImage(setup.output) { throw SetupError(line) }
            throw Self.failure("box setup failed", setup)
        }
        // The project's own disk has it now.
        _ = try await asRoot("rv-clear", ["/bin/rm", "-rf", Self.sourceStage])
        return BoxGuestInitOutput.ownerLines(setup.output)
    }

    /// The plan's own first mount, before the settle that reads the tree on
    /// that disk. The plan finds it there and goes on; on the Mac the runtime
    /// mounts the disks before anything runs.
    private func mountProject() async throws {
        guard let disk = plan.disks.first(where: { $0.role == .project }) else { return }
        let step = BoxGuestPlan.render([.mountDisk(device: disk.guestDevice, at: disk.guestMount)])
        let mounted = try await asRoot(
            "rv-project-disk",
            ["/bin/sh", "-c", #"cat > "$2" && exec "$1" "$2""#, "rv-project-disk", BoxVMBoot.initPath, "/run/rv/box/project-disk"],
            environment: ["RV_BOX_USER=\(plan.user)"], input: Self.one(Data(step.utf8)))
        guard mounted.status == 0 else { throw Self.failure("cannot mount the project's disk", mounted) }
    }

    /// Add-ons follow the scratch disk, `vde`.
    static func addonDevice(_ index: Int) -> String {
        "/dev/vd\(Character(UnicodeScalar(UInt8(ascii: "f") + UInt8(index))))"
    }

    package func stageHome(token: String, home: String?) async -> Bool {
        guard BoxHomeStage.isToken(token) else { return false }
        await bringReview()
        let staged = "\(Self.homeStage)/\(token)"
        do {
            try await unpack(TreeArchive("\(plan.homeStageShare)/\(token)"), into: staged)
            // The image's user copies them into its home, and only reads here.
            let opened = try await asRoot("rv-home", ["/bin/chmod", "-R", "u=rwX,go=rX", staged])
            guard opened.status == 0 else { throw Self.failure("cannot open the home files", opened) }
        } catch {
            report("the box home files did not reach the box: \(error)")
            return false
        }
        return await copyStagedHome(token: token, home: home)
    }

    /// rv's review of the agent's code. On the Mac the VM shares rv's tools
    /// folder; here the script goes in before each agent starts, when it is
    /// not there yet. Without it Claude's review hooks do nothing, so a
    /// failure is said and the agent starts.
    func bringReview() async {
        let script: Data
        do {
            guard let found = try BoxDiskFiles.smallFile(review) else { return }
            script = found
        } catch {
            report("rv review does not run in this box: \(error)")
            return
        }
        guard reviewInGuest.withLock({ $0 }) != script else { return }
        let target = "\(MicroVMGuest.toolsMount)/\(MicroVMGuest.reviewName)"
        do {
            let brought = try await asRoot(
                "rv-review", ["/bin/sh", "-c", Self.toolScript, "rv-review", target, String(script.count)],
                input: Self.one(script))
            guard brought.status == 0 else { throw Self.failure("cannot copy the script", brought) }
            reviewInGuest.withLock { $0 = script }
        } catch {
            report("rv review does not run in this box: \(error)")
        }
    }

    package func dropHome(token: String) async {
        guard BoxHomeStage.isToken(token) else { return }
        _ = try? await asRoot("rv-clear", ["/bin/rm", "-rf", "\(Self.homeStage)/\(token)"])
    }

    /// The guest's clock can fall behind while the VM rests or the host
    /// sleeps, and sign-ins and TLS fail minutes behind.
    func setClock() async {
        _ = try? await asRoot("rv-clock", ["/bin/date", "-s", "@\(Self.now)"])
    }

    private func unpack(_ archive: TreeArchive, into folder: String) async throws {
        let answer = try await asRoot(
            "rv-copy", ["/bin/sh", "-c", Self.unpackScript, "rv-copy", folder], input: archive.stream)
        // First: a stream cut short can still unpack without a complaint.
        if let failure = await archive.failure { throw SetupError("\(failure)") }
        guard answer.status == 0 else { throw Self.failure("cannot copy files into the box", answer) }
    }

    /// Runs `arguments` to its end; what it printed, both streams together.
    func asRoot(
        _ name: String, _ arguments: [String], environment: [String] = [], input: AsyncStream<Data>? = nil
    ) async throws -> (status: Int32, output: String) {
        let output = CapturedOutput()
        var command = BoxGuestCommand(name: name, arguments: arguments)
        command.account = .root
        command.environment = ["PATH=\(MicroVMGuest.defaultPath)"] + environment
        command.input = input
        command.output = output
        command.errors = output
        let process = try await self.command(command)
        try await process.start()
        let status = try await process.wait()
        await process.close()
        return (status, output.text)
    }

    private static func failure(_ what: String, _ answer: (status: Int32, output: String)) -> SetupError {
        let detail = BoxGuestInitOutput.printable(
            answer.output.trimmingCharacters(in: .whitespacesAndNewlines), keepingNewlines: true)
        return SetupError("\(what) (exit \(answer.status))\(detail.isEmpty ? "" : ": \(detail)")")
    }

    private static var now: String {
        let now = Date().timeIntervalSince1970
        return String(format: "%.3f", now)
    }

    private static func one(_ data: Data) -> AsyncStream<Data> {
        AsyncStream { continuation in
            continuation.yield(data)
            continuation.finish()
        }
    }
}
