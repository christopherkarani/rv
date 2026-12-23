import Foundation
import RVDomain
import RVHooks
import RVPolicy
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The per-run secret that marks rv's own proof calls (`HookProof`).
///
/// rv writes a fresh nonce to `proof-nonce` in rv's config dir (owner-only,
/// 0600, never through a link) just before a proof run and removes it after,
/// and puts the nonce in each proof payload under `HookProof.markerKey`.
/// rvd and the hook-local evaluator treat a payload as a proof call only
/// when that nonce matches the live file (`HookProofGate`).
///
/// Why this is enough: an agent cannot add a top-level key to the payload
/// its host builds for a real tool call, and a guarded agent's tools are
/// refused rv's config dir. Even with the nonce, a quiet call is only ever
/// the exact `rm -rf ~` evaluation that was denied, which runs nothing.
public struct HookProofNonce: Equatable, Sendable {
    public static let fileName = "proof-nonce"
    /// How long a nonce is good for: longer than the run's 3 s cap.
    public static let lifetime: TimeInterval = 15
    static let maxFileBytes = 256

    public let value: String
    public let expires: Date
    let file: URL

    /// `proof-nonce` in `configDirectory`.
    public static func file(in configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    /// Writes a fresh nonce for one run. Throws when the file cannot be
    /// written owner-only; the caller then runs its proofs unmarked, so
    /// they are logged like any other call (never hidden by mistake).
    public static func issue(configDirectory: URL, now: Date = Date()) throws -> HookProofNonce {
        var generator = SystemRandomNumberGenerator()
        let value = (0..<32).map { _ in UInt8.random(in: 0...255, using: &generator).paddedDigits(width: 2, radix: 16) }.joined()
        let expires = now.addingTimeInterval(lifetime)
        let nonce = HookProofNonce(value: value, expires: expires, file: file(in: configDirectory))
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let temporary = configDirectory.appendingPathComponent(".\(fileName).\(value.prefix(12))")
        // unsafe: open, rename, unlink get String arguments as C strings that live for the call; buffer
        // pointers are used only inside their closure, with the buffer's own count.
        let fd = unsafe open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let bytes = Array("\(value) \(Int(expires.timeIntervalSince1970.rounded(.down)))\n".utf8)
        let wrote = bytes.withUnsafeBytes { unsafe write(fd, $0.baseAddress, $0.count) }
        let mode = fchmod(fd, 0o600)
        close(fd)
        guard wrote == bytes.count, mode == 0, unsafe rename(temporary.path, nonce.file.path) == 0 else {
            unsafe unlink(temporary.path)
            throw CocoaError(.fileWriteUnknown)
        }
        return nonce
    }

    /// Removes the file if it still holds this nonce (a later run may have
    /// replaced it).
    public func retire() {
        // unsafe: unlink gets String arguments as C strings that live for the call.
        if Self.readValue(file) == value { unsafe unlink(file.path) }
    }

    /// Whether `candidate` is the live nonce in `configDirectory` at `now`:
    /// a regular file this user owns that no one else can read or write,
    /// not a link, not expired and not dated past one lifetime from now.
    /// Any doubt is false.
    public static func isLive(_ candidate: String, configDirectory: URL, now: Date = Date()) -> Bool {
        guard HookProof.isNonceShaped(candidate),
              let (value, expiry) = readEntry(file(in: configDirectory)),
              expiry > now.timeIntervalSince1970,
              expiry <= now.timeIntervalSince1970 + lifetime + 1
        else { return false }
        return constantTimeEqual(Array(value.utf8), Array(candidate.utf8))
    }

    static func readValue(_ file: URL) -> String? { readEntry(file)?.0 }

    private static func readEntry(_ file: URL) -> (String, TimeInterval)? {
        // unsafe: open gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`info`) that outlive the call; buffer pointers are used only inside their closure, with the
        // buffer's own count.
        let fd = unsafe open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard unsafe fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(),
              (info.st_mode & 0o077) == 0,
              info.st_size > 0, info.st_size <= maxFileBytes
        else { return nil }
        var buffer = [UInt8](repeating: 0, count: maxFileBytes)
        let count = buffer.withUnsafeMutableBytes { unsafe read(fd, $0.baseAddress, $0.count) }
        guard count > 0, let text = String(bytes: buffer[0..<count], encoding: .utf8) else { return nil }
        let parts = text.trimmingCharacters(in: .newlines).split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 2, HookProof.isNonceShaped(String(parts[0])),
              let expiry = TimeInterval(String(parts[1]))
        else { return nil }
        return (String(parts[0]), expiry)
    }

    private static func constantTimeEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices { difference |= lhs[index] ^ rhs[index] }
        return difference == 0
    }
}

/// Whether one hook call is rv's own proof call, and what that changes:
/// only where its record goes, never its decision.
///
/// A call is quiet when its payload carries a live nonce (`HookProofNonce`)
/// and it decodes, through the host's own codec, to a shell call of
/// exactly `HookProof.command`. Even then only a denied evaluation is kept
/// out of the decision log, the denial ledger and audit trail, the menu
/// bar's live events, analytics and notifications; an allow (a proof that
/// failed) is recorded like any call. No ask-queue row or unlock code is
/// minted for a quiet call: nobody will retry it.
public enum HookProofGate {
    /// Bound around one hook call by rvd and the hook-local evaluator.
    @TaskLocal public static var quiet = false

    public static func isQuiet(host: HookHost, stdin: String, configDirectory: URL, now: Date = Date()) -> Bool {
        guard let nonce = HookProofWire.marker(in: stdin),
              HookProofNonce.isLive(nonce, configDirectory: configDirectory, now: now),
              case .request(.shell(_, let command, _, _)) = productionHostCodec(host).decode(stdin)
        else { return false }
        return command.rawValue == HookProof.command
    }

    /// Whether a quiet call's evaluation is kept out of the records: a deny.
    public static func hides(_ result: EvaluationResult) -> Bool {
        if case .deny = result.decision { return true }
        return false
    }

    /// The effects a quiet call still writes: everything but its own rule
    /// denial rows. Observed (watch mode) and indeterminate rows stay,
    /// unless the call itself ended in a deny (`denied`): then the proof
    /// worked, and an observed copy of its stop is dropped too (19 Dec:
    /// 200 of 334 would-stop rows were doctor's proofs, crowding the
    /// 200-row ledger). An indeterminate row always stays.
    static func quieted(_ effects: [GatedEffect], denied: Bool = false) -> [GatedEffect] {
        guard quiet else { return effects }
        return effects.filter { effect in
            guard case .denialRow(let row) = effect, row.indeterminate == nil else { return true }
            return row.observed && denied == false
        }
    }

    /// `isQuiet` against rv's config dir under `home`; false with no home.
    static func isQuiet(host: HookHost, stdin: String, home: HomeDirectory?, now: Date) -> Bool {
        guard let home else { return false }
        return isQuiet(host: host, stdin: stdin, configDirectory: RVPolicyPaths.configDirectory(home: home), now: now)
    }

    /// rvd's analytics recorder for a call: a quiet call's deny is not counted.
    static func recording(
        _ record: @escaping @Sendable (EvaluationResult) -> Void, quiet: Bool
    ) -> @Sendable (EvaluationResult) -> Void {
        guard quiet else { return record }
        return { result in if hides(result) == false { record(result) } }
    }

    /// `world` for a quiet call: no unlock code, no pending row. The
    /// evaluation ports are untouched.
    static func quieting(_ world: HookEvaluateWorld, quiet: Bool = true) -> HookEvaluateWorld {
        guard quiet else { return world }
        var world = world
        world.mintOnDeny = { _, _ in nil }
        if world.mintOnDenyWithCommand != nil {
            world.mintOnDenyWithCommand = { @Sendable _, _, _ in nil }
        }
        world.recordHostAsk = { _, _ in }
        return world
    }
}
