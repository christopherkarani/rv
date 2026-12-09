#if os(Linux)
import Foundation
import Glibc

/// Starts Firecracker for a `FirecrackerMachine`: writes its
/// configuration owner-only into the box's run directory and execs
/// `firecracker --no-api --config-file <file> --id <id>`. No API socket:
/// nothing on the host can reconfigure the VM after boot.
///
/// Not yet: the jailer (chroot, cgroups, a dedicated uid), which a
/// production launch should add, and the vminitd driver that runs the
/// agent inside. Both follow the Mac micro-VM's runner in
/// `Packages/rv-microvm`.
public enum FirecrackerProcess {
    public enum Failure: Error, Equatable, Sendable {
        case invalid(FirecrackerMachine.Invalid)
        case configurationNotWritten(String)
        case launchFailed(String)
    }

    /// The configuration file inside `runDirectory`.
    public static func configurationPath(runDirectory: String) -> String {
        runDirectory + "/firecracker.json"
    }

    /// The argv after the binary.
    public static func arguments(configurationPath: String, id: String) -> [String] {
        ["--no-api", "--config-file", configurationPath, "--id", id]
    }

    /// Starts the VM and returns the running process; the caller waits
    /// on it and ends it. `runDirectory` must exist and be the box's own.
    public static func start(
        _ machine: FirecrackerMachine,
        binary: String,
        runDirectory: String,
        id: String,
        standardOutput: FileHandle? = nil,
        standardError: FileHandle? = nil
    ) -> Result<Process, Failure> {
        let data: Data
        switch machine.configuration() {
        case .failure(let invalid): return .failure(.invalid(invalid))
        case .success(let built): data = built
        }
        let path = configurationPath(runDirectory: runDirectory)
        let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return .failure(.configurationNotWritten(path)) }
        let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        close(descriptor)
        guard written == data.count else { return .failure(.configurationNotWritten(path)) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments(configurationPath: path, id: id)
        process.environment = [:]
        process.currentDirectoryURL = URL(fileURLWithPath: runDirectory)
        process.standardInput = FileHandle.nullDevice
        if let standardOutput { process.standardOutput = standardOutput }
        if let standardError { process.standardError = standardError }
        do {
            try process.run()
        } catch {
            return .failure(.launchFailed(String(describing: error)))
        }
        return .success(process)
    }
}
#endif
