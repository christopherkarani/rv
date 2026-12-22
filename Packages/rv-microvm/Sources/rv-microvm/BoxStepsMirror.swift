import Darwin
import Foundation
import RVMicroVMCore

/// Keeps what the box's agents did on the Mac (``BoxStepsRecord``): every
/// couple of seconds while an agent runs, and once more when one ends, the
/// holder asks the guest for new lines of each agent session log
/// (``BoxStepsWire``) and appends the rows to the log's mirror. rv term
/// reads the mirrors, so a run's steps show live and stay after the box
/// stops. Owner-only files, kept ``BoxStepsRecord/keepSeconds``.
///
/// One pull at a time: a periodic pull that finds one running skips, the
/// last pull of a session waits for it, so no offset is read twice.
actor BoxStepsMirror {
    /// Longest a last pull may hold an agent's exit.
    static let finalLimit: Duration = .seconds(3)
    /// Longest a periodic pull runs before the next one.
    static let pullLimit: Duration = .seconds(10)

    private let directory: String
    /// The project folder, written once beside the mirrors so `rv budget`
    /// names the folder a box's spend came from.
    private let folder: String
    private var offsets: [String: Int]?
    private var pulling = false
    private var pruned = false

    init(layout: BoxProjectVMLayout, folder: String) {
        directory = BoxStepsRecord.directory(stateRoot: layout.stateRoot, project: layout.project)
        self.folder = folder
    }

    /// Reads what is new from every log. `final`: a session ended; wait for
    /// a pull already running, then pull.
    func pull(_ machine: BoxMachine, final: Bool) async {
        if pulling {
            guard final else { return }
            for _ in 0..<50 where pulling { try? await Task.sleep(for: .milliseconds(100)) }
            guard pulling == false else { return }
        }
        pulling = true
        defer { pulling = false }
        guard prepare() else { return }
        // A last pull holds the agent's exit: it gets a few seconds. What it
        // leaves unread stays in the log and comes at the box's next start.
        let deadline = ContinuousClock.now + (final ? BoxStepsMirror.finalLimit : BoxStepsMirror.pullLimit)
        guard let listing = await machine.turn(.steps), listing.status == 0,
            case .listed(let logs)? = BoxStepsAnswer.parse(listing.stdout, read: false)
        else { return }
        var known = offsets ?? [:]
        for listed in logs where ContinuousClock.now < deadline {
            let file = "\(directory)/\(BoxStepsRecord.fileName(listed.log))"
            guard var next = BoxStepsRecord.next(listed, offset: known[listed.log.path]) else { continue }
            if next.restart { unlink(file) }
            for _ in 0..<BoxStepsRecord.readsPerPull where ContinuousClock.now < deadline {
                guard let offset = BoxStepsOffset(next.from),
                    let read = await machine.turn(.steps(listed.log, from: offset)), read.status == 0,
                    case .read(let after, let size, let rows)? = BoxStepsAnswer.parse(read.stdout, read: true),
                    after >= next.from
                else { break }
                if rows.isEmpty == false, append(rows, to: file) == false { break }
                known[listed.log.path] = after
                guard after > next.from, after < size else { break }
                next = (after, false)
            }
        }
        offsets = known
        try? writeAtomically(BoxStepsRecord.encode(known), to: "\(directory)/\(BoxStepsRecord.offsetsName)")
    }

    /// The folder, owner-only, its offsets read once, and mirrors older
    /// than a week gone (once per holder).
    private func prepare() -> Bool {
        do {
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return false
        }
        let folderFile = "\(directory)/\(BoxStepsRecord.folderName)"
        if (try? String(contentsOfFile: folderFile, encoding: .utf8)) != folder {
            try? writeAtomically(folder, to: folderFile)
        }
        if offsets == nil {
            let text = (try? String(contentsOfFile: "\(directory)/\(BoxStepsRecord.offsetsName)", encoding: .utf8)) ?? ""
            offsets = BoxStepsRecord.decode(text)
        }
        if pruned == false {
            pruned = true
            prune()
        }
        return true
    }

    private func prune() {
        let cutoff = Date().addingTimeInterval(-Double(BoxStepsRecord.keepSeconds))
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return }
        for name in names {
            guard BoxStepsRecord.log(fileName: name) != nil else { continue }
            let path = "\(directory)/\(name)"
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                modified < cutoff
            else { continue }
            unlink(path)
        }
    }

    /// Appends rows, one a line, to an owner-only file; never through a
    /// link, never past the size cap.
    private func append(_ rows: [String], to path: String) -> Bool {
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, Int(info.st_size) < BoxStepsRecord.maximumFileBytes
        else { return false }
        let bytes = Array((rows.joined(separator: "\n") + "\n").utf8)
        var written = 0
        while written < bytes.count {
            let count = bytes[written...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            written += count
        }
        return true
    }
}
