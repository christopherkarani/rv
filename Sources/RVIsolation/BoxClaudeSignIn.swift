#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Claude's own login (``BoxClaudeLogin``) seen from outside the boxes: is
/// one there, and take it away. Everything rv does about it on the host is
/// in this type. It looks at names and deletes files; it never opens the
/// login, nor a disk that has one on it.
package struct BoxClaudeSignIn: Sendable {
    /// Where boxes keep the login on this host.
    package enum Place: Equatable, Sendable {
        /// One folder that every box on a Mac shares.
        case sharedFolder
        /// A disk of each project's own: Firecracker shares no folders.
        case projectDisks

        package static var here: Place {
            #if os(macOS)
            .sharedFolder
            #else
            .projectDisks
            #endif
        }
    }

    /// What a box said when it was asked to remove its login.
    package enum Answer: Equatable, Sendable {
        case removed
        case notRunning
        /// It runs, or may, and did not say that the login is gone.
        case unknown
    }

    /// How a sign-out ended.
    package enum SignedOut: Equatable, Sendable {
        case nothingThere
        case everywhere
        /// Nothing is left for a later start, but these boxes run and did
        /// not say that their login is gone.
        case exceptRunning([BoxProjectID])
    }

    package struct Failure: Error, Equatable, Sendable {
        package let path: String
        package let reason: String
    }

    /// `~/.config/rv/microvm`.
    package let stateRoot: String
    package let place: Place

    package init(stateRoot: String, place: Place = .here) {
        self.stateRoot = stateRoot
        self.place = place
    }

    /// Whether Claude starts signed in in `project`'s box, as far as a file
    /// that exists can say. False when that is unknown.
    package func isSignedIn(project: String) -> Bool {
        switch place {
        case .sharedFolder:
            return Self.isRegularFile(sharedLogin)
        case .projectDisks:
            guard let id = BoxProjectIdentity.id(forCanonicalProject: project) else { return false }
            let layout = BoxProjectVMLayout(stateRoot: stateRoot, project: id)
            // A disk that was deleted took the login with it, whatever the
            // box wrote down before.
            guard Self.isRegularFile(layout.loginDisk),
                let data = BoxFileRead.contents(layout.stateFile, limit: 1 << 20),
                let record = try? JSONDecoder().decode(BoxVMRecord.self, from: data)
            else { return false }
            return record.claudeSignedIn == true
        }
    }

    /// Signs Claude out of every box. `ask` has a running box remove its
    /// login; it is asked before the box's disk is deleted, because a VM
    /// that has the disk open keeps what is on it until it ends.
    package func signOut(ask: (BoxProjectID) -> Answer) -> Result<SignedOut, Failure> {
        switch place {
        case .sharedFolder:
            return Self.delete(sharedLogin).map { $0 ? .everywhere : .nothingThere }
        case .projectDisks:
            var found = false
            var running: [BoxProjectID] = []
            var failure: Failure?
            for id in projects() {
                switch ask(id) {
                case .removed: found = true
                case .notRunning: break
                case .unknown: running.append(id)
                }
                switch Self.delete(BoxProjectVMLayout(stateRoot: stateRoot, project: id).loginDisk) {
                case .success(let deleted): found = found || deleted
                // The others still go.
                case .failure(let why): failure = failure ?? why
                }
            }
            if let failure { return .failure(failure) }
            if running.isEmpty == false { return .success(.exceptRunning(running)) }
            return .success(found ? .everywhere : .nothingThere)
        }
    }

    /// Has `box` remove its login if it runs (`rv-microvm sign-out`). With
    /// no helper to ask through, a box whose holder lives stays unknown.
    package func askToRemove(_ box: BoxProjectID, helper: String?) -> Answer {
        guard let helper, let ran = BoxTurnHelper.run([helper, "sign-out", "--box-id", box.rawValue]) else {
            return isHeld(box) ? .unknown : .notRunning
        }
        switch ran.status {
        case 0: return .removed
        case BoxTurnVerb.notRunningStatus: return .notRunning
        default: return .unknown
        }
    }

    /// Whether the holder that `box`'s roster names is alive.
    private func isHeld(_ box: BoxProjectID) -> Bool {
        let layout = BoxProjectVMLayout(stateRoot: stateRoot, project: box)
        guard let data = BoxFileRead.contents(layout.seatRoster, limit: 1 << 20),
            let roster = try? JSONDecoder().decode(BoxSeatRoster.self, from: data).checked()
        else { return false }
        return kill(roster.holderPID, 0) == 0 || errno == EPERM
    }

    private var sharedLogin: String { "\(BoxClaudeLogin.hostFolder(stateRoot: stateRoot))/\(BoxClaudeLogin.fileName)" }

    private func projects() -> [BoxProjectID] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "\(stateRoot)/projects")) ?? []
        return names.sorted().compactMap(BoxProjectID.init)
    }

    /// By `lstat` alone: a link is not a login.
    private static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// Deletes the name `path`, never what a link leads to. False when
    /// there was none.
    private static func delete(_ path: String) -> Result<Bool, Failure> {
        if unlink(path) == 0 { return .success(true) }
        if errno == ENOENT || errno == ENOTDIR { return .success(false) }
        return .failure(Failure(path: path, reason: String(cString: strerror(errno))))
    }
}
