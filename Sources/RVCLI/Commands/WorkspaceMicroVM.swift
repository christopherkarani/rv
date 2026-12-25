import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import RVPolicy

/// `rv workspace run --microvm`: option validation and image preparation.
///
/// The workspace host launches the VM; this side only makes sure the image
/// is cached first, so the launch itself never touches the network.
enum WorkspaceMicroVM {
    #if os(macOS)
    private static let onLinux = false
    #else
    private static let onLinux = true
    #endif

    /// Says the box helper's own lines before the command starts. They are
    /// no part of the command's output, which may go to a file or a program.
    /// In a raw terminal a line has to say that it starts at the left.
    ///
    /// Nil without a VM: no helper speaks there, and lines or marks that look
    /// like one's come from the agent, which could send rv away with them.
    static func notes(
        of options: MicroVMLaunchOptions?, to hear: @escaping (String) -> Void = say
    ) -> ((String) -> Void)? {
        options.map { _ in hear }
    }

    /// A command whose VM never started it. The host knows only that much;
    /// `reason` is what the VM's own helper left (``BoxStartFailureNote``).
    static func neverStartedText(reason: String?) -> String {
        guard let reason else { return "the box didn't get going in time; run the command again" }
        return "the box stopped while it was starting: \(DisplayedText.field(reason)); run the command again"
    }

    /// After a command in a box's VM, or a close that ended one: the work of
    /// a command that ran beside another, as a branch in your repository.
    static func bringSeatsHome(project: String) {
        // The folder the project's host started from here uses.
        guard let home = BoxRun.passwdHome(), let configDirectory = HomeDirectory.processConfigDirectory() else { return }
        let lines = BoxSeatFlow.afterRun(project: project, home: home, configDirectory: configDirectory)
        for line in lines { FileHandle.standardError.write(Data((line + "\n").utf8)) }
    }

    private static func say(_ note: String) {
        let end = isatty(STDERR_FILENO) == 1 ? "\r\n" : "\n"
        FileHandle.standardError.write(Data(("rv-microvm: " + DisplayedText.field(note) + end).utf8))
    }

    /// Nil on a Mac without either flag: the command runs in the cage. On
    /// Linux every command runs in the project's box, from rv's own image.
    static func options(
        image: String?, macOSImage: String?, cpus: Int?, memoryMiB: Int?, onLinux: Bool = Self.onLinux
    ) throws -> MicroVMLaunchOptions? {
        var image = image
        if onLinux {
            let own = BoxAgentImage.current.reference
            guard macOSImage == nil else { throw ValidationError("--macvm needs a Mac") }
            guard image == nil || image == own else {
                throw ValidationError("on Linux a box boots only rv's own image; leave --microvm out to use it")
            }
            image = own
        }
        switch (image, macOSImage) {
        case (nil, nil):
            if cpus != nil || memoryMiB != nil {
                throw ValidationError("--cpus and --memory-mib require --microvm or --macvm")
            }
            return nil
        case (.some, .some):
            throw ValidationError("--microvm and --macvm are mutually exclusive")
        case (let image?, nil):
            guard let options = MicroVMLaunchOptions(image: image, cpus: cpus, memoryMiB: memoryMiB) else {
                throw ValidationError(
                    "--microvm needs an image reference; --cpus must be \(MicroVMLaunchOptions.cpuRange.lowerBound)-\(MicroVMLaunchOptions.cpuRange.upperBound) and --memory-mib \(MicroVMLaunchOptions.memoryRangeMiB.lowerBound) or more"
                )
            }
            return options
        case (nil, let name?):
            guard let options = MicroVMLaunchOptions(image: name, guest: .macOS, cpus: cpus, memoryMiB: memoryMiB) else {
                throw ValidationError(
                    "--macvm needs a prepared image name (1-\(MicroVMLaunchOptions.macOSImageNameBytes) lowercase letters, digits or '-'); --cpus must be \(MicroVMLaunchOptions.cpuRange.lowerBound)-\(MicroVMLaunchOptions.cpuRange.upperBound) and --memory-mib \(MicroVMLaunchOptions.macOSMinimumMemoryMiB) or more"
                )
            }
            return options
        }
    }

    static func statusArguments(image: String) -> [String] { ["status", "--image", image] }
    static func prepareArguments(image: String) -> [String] { ["prepare", "--image", image] }

    /// Linux: the folder the project's host boots from, by name. A Mac's
    /// helper finds the same one from HOME.
    private static func rootArguments(_ options: MicroVMLaunchOptions) -> [String] {
        #if os(macOS)
        []
        #else
        guard options.guest == .linux else { return [] }
        return MicroVMHelper.currentStateRoot().map { ["--root", $0] } ?? []
        #endif
    }

    /// A Linux image is pulled on first use. A macOS image is a ~26 GB
    /// download plus an install, so it is only ever built on request.
    static func preparesImplicitly(_ options: MicroVMLaunchOptions) -> Bool { options.guest == .linux }

    static func prepareInstruction(_ options: MicroVMLaunchOptions) -> String {
        ([MicroVMHelper.executableName(for: options.guest)] + prepareArguments(image: options.image)).joined(separator: " ")
    }

    /// Why a VM image is not ready to launch. `message` is the text
    /// `rv workspace run` prints; `rv box` words it its own way.
    enum Unready: Error, Equatable, CustomStringConvertible {
        /// `"\(error)"` prints `message`, never the case name.
        var description: String { message }

        /// `rv-microvm` / `rv-macvm` is not next to rv.
        case helperMissing(MicroVMGuest)
        /// A macOS image is built only on request (about 26 GB).
        case notPrepared(MicroVMLaunchOptions)
        /// Preparing the image failed with the helper's exit status.
        case prepareFailed(MicroVMLaunchOptions, status: Int32)
        /// A download stopped (`rv-microvm prepare` said why): what arrived
        /// is kept, and the next start picks it up. `detail` is the helper's
        /// own words, for `--verbose`.
        case downloadStopped(MicroVMLaunchOptions, MicroVMPrepareFailure, detail: String)
        /// The helper could not be started at all.
        case helperUnstartable(path: String, detail: String)

        var message: String {
            switch self {
            case .helperMissing(.linux):
                "VM launches need \(MicroVMHelper.executableName(for: .linux)) next to rv; reinstall rv or run Scripts/build-microvm.sh"
            case .helperMissing(.macOS):
                // Releases built with an SDK older than macOS 27 leave it out.
                "macOS VM launches need \(MicroVMHelper.executableName(for: .macOS)) next to rv, and this rv was built without it; "
                    + "build it with Scripts/build-microvm.sh using the macOS 27 SDK"
            case .notPrepared(let options):
                "macOS image \(options.image) is not prepared; build it once with: \(prepareInstruction(options))"
            case .prepareFailed(let options, let status) where options.guest == .macOS:
                "macOS image \(options.image) could not be prepared (\(MicroVMHelper.executableName(for: .macOS)) exit \(status))"
            case .prepareFailed(let options, let status):
                "micro-VM image \(options.image) could not be prepared (rv-microvm exit \(status))"
            case .downloadStopped(let options, let why, _):
                "micro-VM image \(options.image) could not be fetched (\(why.rawValue)); what arrived is kept: run the same command again to pick it up"
            case .helperUnstartable(let path, let detail):
                "cannot start \(path): \(detail)"
            }
        }
    }

    /// Cheap offline check first; for Linux, download and unpack only when
    /// it fails. `prepare` reports its own progress on stderr. A macOS
    /// image's status warns on stderr when its guest agent is not this rv's.
    static func ensurePrepared(_ options: MicroVMLaunchOptions, project: String) throws {
        do throws(Unready) {
            try ensureReady(options, project: project)
        } catch {
            throw ValidationError(error.message)
        }
    }

    /// `ensurePrepared` with the reason kept as a value. With `observe`,
    /// the helper's raw lines stay off the terminal: rv gets its progress
    /// events instead (`MicroVMPrepareEvent`) and draws its own line.
    static func ensureReady(
        _ options: MicroVMLaunchOptions, project: String, stamped: Bool = true,
        observe: (@Sendable (MicroVMPrepareEvent) -> Void)? = nil
    ) throws(Unready) {
        guard let helper = MicroVMHelper.locate(workspace: project, guest: options.guest) else {
            throw .helperMissing(options.guest)
        }
        let warns = options.guest == .macOS
        // A Linux image the last launch found ready with this same helper
        // skips the probe's process launch (`MicroVMReadyStamp`).
        // One stamp per state root: an add-on (`stamped: false`) asks the
        // helper each time rather than push the agent image's stamp out.
        let stamp = stamped ? readyStamp(options, helper: helper) : nil
        if let stamp, MicroVMReadyStamp.isFresh(stamp.key, stateRoot: stamp.stateRoot) { return }
        if try run(helper, statusArguments(image: options.image) + rootArguments(options), output: false, errors: warns) == 0 {
            if let stamp { MicroVMReadyStamp.record(stamp.key, stateRoot: stamp.stateRoot) }
            return
        }
        if let stamp { MicroVMReadyStamp.clear(stateRoot: stamp.stateRoot) }
        guard preparesImplicitly(options) else {
            throw .notPrepared(options)
        }
        if let observe {
            let outcome = try runObserved(helper, prepareArguments(image: options.image) + rootArguments(options), observe: observe)
            guard outcome.status == 0 else {
                guard let why = outcome.failure else { throw .prepareFailed(options, status: outcome.status) }
                throw .downloadStopped(options, why, detail: outcome.detail)
            }
        } else {
            let status = try run(helper, prepareArguments(image: options.image) + rootArguments(options), output: true, errors: true)
            guard status == 0 else {
                throw .prepareFailed(options, status: status)
            }
        }
        if let stamp { MicroVMReadyStamp.record(stamp.key, stateRoot: stamp.stateRoot) }
    }

    /// The helper's run with its progress lines handed to `observe` as
    /// they come and everything else kept (the last 40 lines) for
    /// `--verbose`. A Ctrl-C reaches the helper too (same process group):
    /// it stops, and what it downloaded stays for the next start.
    private static func runObserved(
        _ helper: String, _ arguments: [String], observe: @escaping @Sendable (MicroVMPrepareEvent) -> Void
    ) throws(Unready) -> (status: Int32, failure: MicroVMPrepareFailure?, detail: String) {
        struct Seen: Sendable {
            var pending = Data()
            var others: [String] = []
            var failure: MicroVMPrepareFailure?
        }
        let seen = Locked(Seen())
        let take: @Sendable (String) -> Void = { line in
            if let event = MicroVMPrepareEvent(line: line) {
                if case .failed(let why, _, _) = event { seen.withLock { $0.failure = why } }
                observe(event)
            } else if line.isEmpty == false {
                seen.withLock { seen in
                    seen.others.append(line)
                    if seen.others.count > 40 { seen.others.removeFirst(seen.others.count - 40) }
                }
            }
        }
        let pipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment[MicroVMPrepareEvent.environmentKey] = "1"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        let finished = DispatchSemaphore(value: 0)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                let rest: String? = seen.withLock { seen in
                    defer { seen.pending.removeAll() }
                    return seen.pending.isEmpty ? nil : String(decoding: seen.pending, as: UTF8.self)
                }
                if let rest { take(rest) }
                finished.signal()
                return
            }
            let lines: [String] = seen.withLock { seen in
                seen.pending.append(chunk)
                var lines: [String] = []
                while let newline = seen.pending.firstIndex(of: 0x0A) {
                    lines.append(String(decoding: seen.pending[seen.pending.startIndex..<newline], as: UTF8.self))
                    seen.pending.removeSubrange(seen.pending.startIndex...newline)
                }
                return lines
            }
            lines.forEach(take)
        }
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            throw .helperUnstartable(path: helper, detail: error.localizedDescription)
        }
        // Only the helper holds the write end now: its exit is the pipe's end.
        try? pipe.fileHandleForWriting.close()
        process.waitUntilExit()
        _ = finished.wait(timeout: .now() + 5)
        let result = seen.value
        return (process.terminationStatus, result.failure, result.others.joined(separator: "\n"))
    }

    /// Doctor's offline look: is the image prepared? The ready stamp
    /// first, then `rv-microvm status`, ended after `timeout`. Nil when
    /// the helper could not start or did not answer in time.
    static func imageReady(_ options: MicroVMLaunchOptions, helper: String, timeout: TimeInterval = 3) -> Bool? {
        if let stamp = readyStamp(options, helper: helper),
           MicroVMReadyStamp.isFresh(stamp.key, stateRoot: stamp.stateRoot) { return true }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = statusArguments(image: options.image) + rootArguments(options)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        guard process.isRunning == false else {
            process.terminate()
            return nil
        }
        return process.terminationStatus == 0
    }

    /// The ready stamp's key and folder for a Linux launch, else nil.
    private static func readyStamp(_ options: MicroVMLaunchOptions, helper: String) -> (key: String, stateRoot: String)? {
        guard options.guest == .linux, let home = ProcessInfo.processInfo.environment["HOME"], home.hasPrefix("/"),
            let key = MicroVMReadyStamp.key(image: options.image, helper: helper)
        else { return nil }
        #if os(macOS)
        return (key, MicroVMHelper.stateRoot(home: home, guest: .linux))
        #else
        return MicroVMHelper.currentStateRoot().map { (key, $0) }
        #endif
    }

    /// What `prepare` found or did.
    enum Prepared: Equatable {
        /// `status` said the image is ready; nothing was built.
        case alreadyReady
        /// The image was built or pulled now.
        case built
    }

    /// Builds or pulls the image now, in the foreground, with the helper's
    /// progress on stderr (`rv box setup mac`). An image that is already
    /// ready is left alone: the helper refuses to prepare over one.
    static func prepare(
        _ options: MicroVMLaunchOptions, project: String, willBuild: () -> Void = {}
    ) throws(Unready) -> Prepared {
        try prepare(
            options, helper: MicroVMHelper.locate(workspace: project, guest: options.guest), willBuild: willBuild,
            runHelper: { (helper: String, arguments: [String], output: Bool, errors: Bool) throws(Unready) -> Int32 in
                try run(helper, arguments, output: output, errors: errors)
            })
    }

    /// `prepare` with the helper run passed in: `(path, arguments, show
    /// stdout, show stderr) -> exit status`.
    static func prepare(
        _ options: MicroVMLaunchOptions, helper: String?, willBuild: () -> Void,
        runHelper: (String, [String], Bool, Bool) throws(Unready) -> Int32
    ) throws(Unready) -> Prepared {
        guard let helper else { throw .helperMissing(options.guest) }
        if try runHelper(helper, statusArguments(image: options.image) + rootArguments(options), false, options.guest == .macOS) == 0 {
            return .alreadyReady
        }
        willBuild()
        let status = try runHelper(helper, prepareArguments(image: options.image) + rootArguments(options), true, true)
        guard status == 0 else {
            throw .prepareFailed(options, status: status)
        }
        return .built
    }

    /// `output` and `errors` choose which of the helper's streams reach rv's stderr.
    private static func run(_ helper: String, _ arguments: [String], output: Bool, errors: Bool) throws(Unready) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output ? FileHandle.standardError : FileHandle.nullDevice
        process.standardError = errors ? FileHandle.standardError : FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw .helperUnstartable(path: helper, detail: error.localizedDescription)
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
