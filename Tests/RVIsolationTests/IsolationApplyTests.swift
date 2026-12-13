import Foundation
import RVDomain
import Testing
@testable import RVIsolation
#if canImport(Darwin)
import Darwin
#endif

/// Isolation apply edges this suite encodes before production code:
/// 1. `compileSeatbeltProfile` on a compiled contained `/workspace` plan contains
///    `(version 1)`, `(deny default)`, workspace `file-write*`, and `subpath`
///    with the resolved workspace; does not contain `(allow default)` or an
///    `(allow network` rule
/// 2. contained workspace `/ws` + `RepositoryRoot` `/repo` → profile subpath is
///    `/ws` (resolved), not `/repo`
/// 3. `compileSeatbeltProfile` on observed (and mediated) → `profileNotApplicable`
/// 4. `unavailable().prepare(contained)` → `backendUnavailable` (not observed)
/// 5. `unavailable().prepare(observed)` then `run` → established `.observed`
///    with no session, and no `sandbox-exec` in the argv
/// 6. `unavailable().prepare(mediated)` then `run` → established `.mediated`
///    with no session
/// 7. contained + relative workspace (`"repo"`) → `workspaceMustBeAbsolute`
/// 8. contained + absolute workspace that does not exist → `workspaceDoesNotExist`
/// 9. Successful establishment is `.observed`, `.mediated`, or `.seatbelt`.
///    Landlock is not an `IsolatedRunResult`
/// 10. apply / prepare / run do not call `AgentAuthorization.decide` (no Domain
///     coupling; comment + verification `rg` only)
/// 11. `platform()` family is `.seatbelt` on Darwin and `.landlock` on Linux
/// 15. Darwin `platform().family == .seatbelt`; Linux `platform().family == .landlock`
/// 16. `IsolatedCommand` rejects empty / relative executables
/// 17. `IsolationBackends.apply` establishes observed / mediated without the
///     caller picking `unavailable()`
/// 18. `IsolationBackends.apply` of contained without a usable backend/workspace
///     fails closed
/// 19. `seatbelt().prepare(observed)` is `profileNotApplicable`
/// 20. newline workspace compile is `workspacePathUnsafe`
/// 21. Seatbelt `launchArguments` are `-p` + profile + inner argv
/// 22. `compileSeatbeltRequest` over canned facts assembles deterministically
/// 23. `compileSeatbeltRequest` retarget refusal is `workspacePathUnresolvable`;
///     mode/launch mismatch is `backendMismatch` (not the lossy guarantee error)
/// 24. `resolveSeatbeltFacts` + `compileSeatbeltRequest` matches `prepareSeatbelt`
@Suite("IsolationApply")
struct IsolationApplyTests {
    @Test func workspaceFilesystemMetadata_skipsRootBookkeepingWhenRootOwnedOrOwnersIgnored() {
        // Root-owned daemon directories skip wherever ownership is honored.
        #expect(
            WorkspaceFilesystemMetadata.shouldSkip(
                name: ".fseventsd",
                isRootChild: true,
                isDirectory: true,
                isSymbolicLink: false,
                ownerUid: 0,
                ownersIgnored: false
            )
        )
        // A user-owned copy on an ownership-honoring filesystem is project
        // content and stays scanned.
        #expect(
            WorkspaceFilesystemMetadata.shouldSkip(
                name: ".fseventsd",
                isRootChild: true,
                isDirectory: true,
                isSymbolicLink: false,
                ownerUid: 501,
                ownersIgnored: false
            ) == false
        )
        // Workspace volumes ignore ownership, so the daemon's own
        // directories already show the user's uid and the owner gate cannot
        // discriminate: root-level daemon names skip there regardless.
        #expect(
            WorkspaceFilesystemMetadata.shouldSkip(
                name: ".fseventsd",
                isRootChild: true,
                isDirectory: true,
                isSymbolicLink: false,
                ownerUid: 501,
                ownersIgnored: true
            )
        )
        #expect(
            WorkspaceFilesystemMetadata.shouldSkip(
                name: ".fseventsd",
                isRootChild: false,
                isDirectory: true,
                isSymbolicLink: false,
                ownerUid: 0,
                ownersIgnored: true
            ) == false
        )
        #expect(
            WorkspaceFilesystemMetadata.shouldSkip(
                name: ".fseventsd",
                isRootChild: true,
                isDirectory: false,
                isSymbolicLink: false,
                ownerUid: 0,
                ownersIgnored: true
            ) == false
        )
        #expect(
            WorkspaceFilesystemMetadata.shouldSkip(
                name: ".fseventsd",
                isRootChild: true,
                isDirectory: true,
                isSymbolicLink: true,
                ownerUid: 0,
                ownersIgnored: true
            ) == false
        )
        #expect(
            WorkspaceFilesystemMetadata.shouldSkip(
                name: "project-file",
                isRootChild: true,
                isDirectory: true,
                isSymbolicLink: false,
                ownerUid: 0,
                ownersIgnored: true
            ) == false
        )
    }

    #if os(macOS)
    @Test func workspaceFilesystemMetadata_ownershipCheckHonorsTemporaryDirectory() {
        // The temporary directory honors ownership, and unknown paths fail
        // closed toward honoring it.
        #expect(
            WorkspaceFilesystemMetadata.filesystemIgnoresOwnership(
                path: FileManager.default.temporaryDirectory.path
            ) == false
        )
        #expect(
            WorkspaceFilesystemMetadata.filesystemIgnoresOwnership(
                path: "/nonexistent-rv-probe-\(UUID().uuidString)"
            ) == false
        )
        #expect(
            WorkspaceFilesystemMetadata.filesystemIgnoresOwnership(descriptor: -1) == false
        )
    }

    @Test func hfsSliceDevice_prefersAppleHFSContentHint() {
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0">
            <dict>
                <key>system-entities</key>
                <array>
                    <dict>
                        <key>dev-entry</key>
                        <string>/dev/disk20</string>
                        <key>content-hint</key>
                        <string>GUID_partition_scheme</string>
                    </dict>
                    <dict>
                        <key>dev-entry</key>
                        <string>/dev/disk20s1</string>
                        <key>content-hint</key>
                        <string>Apple_HFS</string>
                        <key>volume-kind</key>
                        <string>hfs</string>
                    </dict>
                </array>
            </dict>
            </plist>
            """
        #expect(hfsSliceDevice(inPlist: plist) == "/dev/disk20s1")
    }

    @Test func hfsSliceDevice_fallsBackToSolePartition() {
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0">
            <dict>
                <key>system-entities</key>
                <array>
                    <dict>
                        <key>dev-entry</key>
                        <string>/dev/disk20</string>
                    </dict>
                    <dict>
                        <key>dev-entry</key>
                        <string>/dev/disk20s2</string>
                    </dict>
                </array>
            </dict>
            </plist>
            """
        #expect(hfsSliceDevice(inPlist: plist) == "/dev/disk20s2")
        #expect(hfsSliceDevice(inPlist: "not a plist") == nil)
        #expect(hfsSliceDevice(inPlist: "") == nil)
    }
    #endif

    @Test func compileSeatbeltProfile_contained_isDenyDefaultWorkspaceScope()
        throws
    {
        let workspace = try requireWorkspace("/workspace")
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .contained, workspace: workspace)
        )
        let resolved = resolvedWorkspacePath(workspace)
        switch compileSeatbeltProfile(plan) {
        case .success(let profile):
            #expect(profile.source.contains("(version 1)"))
            #expect(profile.source.contains("(deny default)"))
            #expect(profile.source.contains("(allow default)") == false)
            #expect(profile.source.contains("(allow network") == false)
            #expect(profile.source.contains("file-write*"))
            #expect(profile.source.contains("(allow signal (target same-sandbox))"))
            #expect(profile.source.contains("(allow signal (target self))") == false)
            #expect(profile.source.contains("(allow signal (signal-number") == false)
            #expect(profile.source.contains("(deny file-link)"))
            #expect(profile.source.contains("(deny file-clone)"))
            #expect(profile.source.contains("(deny syscall-unix (syscall-number 82))"))
            #expect(profile.source.contains("(deny syscall-unix (syscall-number 147))"))
            #expect(profile.source.contains("(deny syscall-unix (syscall-number 244))") == false)
            #expect(profile.source.contains("(literal \"/dev/null\")"))
            #expect(profile.source.contains("subpath \"\(escapeSBPL(resolved))\""))
            #expect(profile.source.contains("(subpath \"/etc/ssl\")"))
            #expect(profile.source.contains("(subpath \"/private/etc/ssl\")"))
            #expect(profile.source.contains("(subpath \"/var/db/timezone\")"))
            #expect(profile.source.contains("(subpath \"/private/var/db/timezone\")"))
            let again = try #require(try? compileSeatbeltProfile(plan).get())
            #expect(profile.source == again.source)
            #expect(profile.isContainedCompilerOutput)
            #expect(again.isContainedCompilerOutput)
        case .failure(let error):
            recordUnexpectedApplyError(error, expected: "compiled first-slice Seatbelt profile")
        }
    }

    #if os(macOS)
    @Test func workspaceFilesystemMetadata_treeWalkAndCopyKeepProjectNames() throws {
        // Temporary directories honor ownership, so a user-owned daemon
        // name at the root is project content: the walk and the copy keep
        // it, exactly like the nested copy.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-filesystem-metadata-\(UUID().uuidString)")
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-filesystem-metadata-copy-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: destination)
        }

        let rootMetadata = root.appendingPathComponent(".fseventsd", isDirectory: true)
        let nested = root.appendingPathComponent("project/.fseventsd", isDirectory: true)
        try FileManager.default.createDirectory(at: rootMetadata, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("root entry".utf8).write(to: rootMetadata.appendingPathComponent("entry"))
        try Data("nested entry".utf8).write(to: nested.appendingPathComponent("entry"))
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        let sourceFD = root.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        let destinationFD = destination.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard sourceFD >= 0, destinationFD >= 0 else {
            if sourceFD >= 0 { close(sourceFD) }
            if destinationFD >= 0 { close(destinationFD) }
            Issue.record("could not open filesystem metadata test roots")
            return
        }
        defer {
            close(sourceFD)
            close(destinationFD)
        }

        var rootStatus = stat()
        #expect(fstat(sourceFD, &rootStatus) == 0)
        let sourceDevice = UInt64(rootStatus.st_dev)
        let sourceTree = try #require(collectTree(root: sourceFD, checkDevice: sourceDevice))
        #expect(sourceTree[".fseventsd/entry"] != nil)
        #expect(sourceTree["project/.fseventsd/entry"] != nil)

        #expect(copyTree(from: sourceFD, to: destinationFD, expectDevice: sourceDevice))
        let copiedTree = try #require(collectTree(root: destinationFD, checkDevice: sourceDevice))
        #expect(copiedTree[".fseventsd/entry"] != nil)
        #expect(copiedTree["project/.fseventsd/entry"] != nil)
    }

    @Test func workspacePublishDecision_rejectsForeignInodeAndLinkCountChange() {
        let original = WorkspaceInodeStamp(device: 1, inode: 10, linkCount: 1, kind: .regular)
        var extraLink = original
        extraLink.linkCount = 2
        let outside = WorkspaceInodeStamp(device: 1, inode: 99, linkCount: 2, kind: .regular)
        #expect(workspacePublishDecision(snapshot: original, saved: original, onVolume: true) == .update)
        #expect(workspacePublishDecision(snapshot: original, saved: extraLink, onVolume: true) == .reject)
        #expect(workspacePublishDecision(snapshot: original, saved: outside, onVolume: true) == .reject)
        #expect(workspacePublishDecision(snapshot: nil, saved: nil, onVolume: true) == .create)
        #expect(workspacePublishDecision(snapshot: nil, saved: outside, onVolume: true) == .reject)
        #expect(workspacePublishDecision(snapshot: original, saved: original, onVolume: false) == .remove)
        #expect(workspacePublishDecision(snapshot: original, saved: outside, onVolume: false) == .reject)
        #expect(workspacePublishDecision(snapshot: nil, saved: outside, onVolume: false) == .leave)
        let directory = WorkspaceInodeStamp(device: 1, inode: 4, linkCount: 3, kind: .directory)
        var directoryAfterChild = directory
        directoryAfterChild.linkCount = 4
        #expect(
            workspacePublishDecision(snapshot: directory, saved: directoryAfterChild, onVolume: true)
                == .update
        )
        #expect(
            workspacePublishDecision(snapshot: directory, saved: directoryAfterChild, onVolume: false)
                == .remove
        )
        var replacedDirectory = directory
        replacedDirectory.inode = 5
        #expect(
            workspacePublishDecision(snapshot: directory, saved: replacedDirectory, onVolume: true)
                == .reject
        )
        let link = WorkspaceInodeStamp(device: 1, inode: 8, linkCount: 1, kind: .symlink)
        var linkedTwice = link
        linkedTwice.linkCount = 2
        #expect(workspacePublishDecision(snapshot: link, saved: linkedTwice, onVolume: true) == .reject)
    }

    @Test func workspacePublishDecision_resumesAnInterruptedPublish() {
        let original = WorkspaceInodeStamp(device: 1, inode: 10, linkCount: 1, kind: .regular)
        // Already removed by the interrupted pass: nothing left to do.
        #expect(workspacePublishDecision(snapshot: original, saved: nil, onVolume: false) == .leave)
        // Saved name gone but the volume still has it (interrupted
        // symlink replace): create a fresh inode, touch nothing existing.
        #expect(workspacePublishDecision(snapshot: original, saved: nil, onVolume: true) == .create)
        // Already created by the interrupted pass, no alias: update it.
        let created = WorkspaceInodeStamp(device: 1, inode: 77, linkCount: 1, kind: .regular)
        #expect(workspacePublishDecision(snapshot: nil, saved: created, onVolume: true) == .update)
        var aliased = created
        aliased.linkCount = 2
        #expect(workspacePublishDecision(snapshot: nil, saved: aliased, onVolume: true) == .reject)
        let createdDirectory = WorkspaceInodeStamp(device: 1, inode: 78, linkCount: 2, kind: .directory)
        #expect(workspacePublishDecision(snapshot: nil, saved: createdDirectory, onVolume: true) == .update)
    }

    @Test func orphanedSavedTreeIsRestoredByItsMarker() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-orphan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("project", isDirectory: true)
        let saved = root.appendingPathComponent(".rv-saved-ABCDEF012345", isDirectory: true)
        try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
        try Data("work".utf8).write(to: saved.appendingPathComponent("file.txt"))
        let marker = saved.path + ".rv-orphan"
        try Data((workspace.path + "\n").utf8).write(to: URL(fileURLWithPath: marker))
        #expect(recoverOrphanedSavedTree(at: workspace.path) == .restored)
        #expect(try Data(contentsOf: workspace.appendingPathComponent("file.txt")) == Data("work".utf8))
        #expect(FileManager.default.fileExists(atPath: marker) == false)
        #expect(recoverOrphanedSavedTree(at: workspace.path) == .none)

        // An occupied non-empty workspace is never clobbered.
        let savedAgain = root.appendingPathComponent(".rv-saved-ABCDEF012346", isDirectory: true)
        try FileManager.default.createDirectory(at: savedAgain, withIntermediateDirectories: true)
        try Data((workspace.path + "\n").utf8)
            .write(to: URL(fileURLWithPath: savedAgain.path + ".rv-orphan"))
        #expect(recoverOrphanedSavedTree(at: workspace.path) == .blocked)
        #expect(FileManager.default.fileExists(atPath: savedAgain.path))
    }

    @Test(.enabled(if: getuid() != 0, "root reads through an unreadable parent"))
    func orphanRecoveryBlocksWhenParentIsUnreadable() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-orphan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            chmod(root.path, 0o700)
            try? FileManager.default.removeItem(at: root)
        }
        let workspace = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        // Search-only parent: the workspace resolves, but no orphan marker
        // can be ruled out, so recovery must fail closed.
        #expect(chmod(root.path, 0o300) == 0)
        #expect(recoverOrphanedSavedTree(at: workspace.path) == .blocked)
    }
    #endif

    @Test func containedLaunchResult_reportsTeardownFailure() throws {
        let success = Result<IsolatedRunResult, IsolationApplyError>.success(
            IsolatedRunResult(established: .observed, exitStatus: 0)
        )
        let cancelled = Result<IsolatedRunResult, IsolationApplyError>.failure(.cancelled)
        let childFailure = Result<IsolatedRunResult, IsolationApplyError>.failure(.processSpawnFailed)
        let restored = Result<Void, IsolationApplyError>.success(())
        let restoreFailure = Result<Void, IsolationApplyError>.failure(.workspaceInodeBoundaryFailed)
        #expect(containedLaunchResult(child: success, teardown: restored) == success)
        #expect(containedLaunchResult(child: childFailure, teardown: restored) == childFailure)
        #expect(
            containedLaunchResult(child: success, teardown: restoreFailure)
                == .failure(.workspaceInodeBoundaryFailed)
        )
        #expect(
            containedLaunchResult(child: childFailure, teardown: restoreFailure)
                == .failure(.workspaceInodeBoundaryFailed)
        )
        // .cancelled means the leader is dead and the volume was unmounted.
        // A restore that leaves the mount is the teardown error.
        #expect(
            containedLaunchResult(child: cancelled, teardown: restoreFailure)
                == .failure(.workspaceInodeBoundaryFailed)
        )
        #expect(containedLaunchResult(child: cancelled, teardown: restored) == cancelled)
    }

    @Test func compileSeatbeltProfile_contained_writeLimitIsWorkspaceNotRepositoryRoot() throws {
        let workspace = try requireWorkspace("/ws")
        let root = try requireRepositoryRoot("/repo")
        let plan = try requirePlan(
            IsolationCompileRequest(
                requested: .contained,
                workspace: workspace,
                repositoryRoot: root
            )
        )
        let resolvedWorkspace = resolvedWorkspacePath(workspace)
        let resolvedRepo = URL(fileURLWithPath: root.rawValue).resolvingSymlinksInPath().path
        switch compileSeatbeltProfile(plan) {
        case .success(let profile):
            #expect(profile.source.contains("subpath \"\(escapeSBPL(resolvedWorkspace))\""))
            #expect(profile.source.contains("subpath \"\(escapeSBPL(resolvedRepo))\"") == false)
            #expect(profile.source.contains("/repo") == false)
        case .failure(let error):
            recordUnexpectedApplyError(error, expected: "profile subpath of workspace /ws")
        }
    }

    @Test func compileSeatbeltProfile_contained_deniesWorkspaceControlWrites() throws {
        let workspace = try requireWorkspace("/workspace")
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .contained, workspace: workspace)
        )
        let resolved = resolvedWorkspacePath(workspace)
        let escaped = escapeSBPL(resolved)
        switch compileSeatbeltProfile(plan) {
        case .success(let profile):
            #expect(profile.source.contains("(deny file-write*"))
            #expect(profile.source.contains("(subpath \"\(escaped)/.git/hooks\")"))
            #expect(profile.source.contains("(subpath \"\(escaped)/.rv\")"))
            #expect(profile.source.contains("(subpath \"\(escaped)/.config/rv\")"))
            #expect(profile.source.contains("(literal \"\(escaped)/.git/config\")"))
            #expect(profile.source.contains("(literal \"\(escaped)/.git\")"))
            #expect(profile.source.contains("(literal \"\(escaped)/.config\")"))
            #expect(profile.source.contains(
                "(deny file-write-data file-write-unlink file-write-create"
            ))
            // `.git/config` sits in the file-write* deny. A literal, so
            // index, objects, and refs stay writable.
            let configLiteral = "(literal \"\(escaped)/.git/config\")"
            if let literal = profile.source.range(of: configLiteral),
                let deny = profile.source.range(
                    of: "(deny file-write*",
                    options: .backwards,
                    range: profile.source.startIndex..<literal.lowerBound
                )
            {
                let between = profile.source[deny.upperBound..<literal.lowerBound]
                #expect(between.contains("(deny ") == false)
            } else {
                Issue.record(".git/config literal must sit in the file-write* deny")
            }
            #expect(profile.source.contains("(subpath \"\(escaped)/.git\")") == false)
            #expect(profile.source.contains("(subpath \"\(escaped)/.git/config\")") == false)
        case .failure(let error):
            recordUnexpectedApplyError(error, expected: "control-path deny in contained profile")
        }
    }

    @Test func compileSeatbeltRequest_controlDenyFollowsWorkspaceWriteTree() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let workspace = tree.workspaceURL.path
        var facts = cannedFacts(workspacePath: workspace)
        facts.resources = RuntimeResourceManifest(
            RuntimeResourceProfile(id: "workspace-write", projects: [workspace], writeTrees: [workspace])
        )
        facts.canonical.writeTrees = [workspace]
        let request = try compileSeatbeltRequest(
            plan: tree.contained, command: trueCommand, facts: facts
        ).get()
        let source = try #require(request.seatbeltProfile).source
        let escaped = escapeSBPL(workspace)
        let allow = "(allow file-read* file-write*\n    (subpath \"\(escaped)\"))"
        guard let allowRange = source.range(of: allow) else {
            Issue.record("workspace write-tree allow missing from compiled request")
            return
        }
        let tail = source[allowRange.upperBound...]
        let deny = """
        (deny file-write*
            (subpath \"\(escaped)/.git/hooks\")
            (subpath \"\(escaped)/.rv\")
            (subpath \"\(escaped)/.config/rv\")
            (literal \"\(escaped)/.git/config\"))
        """
        guard let denyRange = tail.range(of: deny) else {
            Issue.record("control-path deny must follow the workspace write-tree allow")
            return
        }
        let afterDeny = String(tail[denyRange.upperBound...])
        // Only more denies (the run-later paths) may follow: an allow that
        // grants file-write after the deny would undo it.
        let laterRules = afterDeny.components(separatedBy: "\n(").dropFirst()
        for rule in laterRules where rule.contains("file-write") {
            #expect(rule.hasPrefix("deny"), "a file-write rule after the control deny must be a deny: \(rule)")
        }
        #expect(afterDeny.contains("(regex "))
    }

    @Test func compileSeatbeltProfile_observedAndMediated_returnsProfileNotApplicable() throws {
        let workspace = try requireWorkspace("/workspace")
        let observed = try requirePlan(
            IsolationCompileRequest(requested: .observed, workspace: workspace)
        )
        let mediated = try requirePlan(
            IsolationCompileRequest(requested: .mediated, workspace: workspace)
        )
        expectProfileNotApplicable(compileSeatbeltProfile(observed))
        expectProfileNotApplicable(compileSeatbeltProfile(mediated))
    }

    @Test func compileSeatbeltRequest_assemblesFromCannedFacts() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let facts = cannedFacts(workspacePath: tree.workspaceURL.path)
        let first = try compileSeatbeltRequest(
            plan: tree.contained, command: trueCommand, facts: facts
        ).get()
        let second = try compileSeatbeltRequest(
            plan: tree.contained, command: trueCommand, facts: facts
        ).get()
        #expect(first == second)
        let profile = try #require(first.seatbeltProfile)
        #expect(profile.source.contains("(version 1)"))
        #expect(profile.source.contains("(literal \"/usr/bin/true\")"))
        #expect(profile.source.contains("(remote tcp \"localhost:*\")"))
        #expect(profile.workspacePath == tree.workspaceURL.path)
        #expect(first.productive == facts.productive)
        #expect(first.resources == nil)
        // Canned profiles are hand-built, not compiler output, even after
        // the full builder chain runs over them.
        #expect(first.seatbeltProfile?.isContainedCompilerOutput == false)
    }

    @Test func compileSeatbeltRequest_retargetedWorkspaceRefuses() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let facts = cannedFacts(
            workspacePath: tree.workspaceURL.path,
            resolvedWorkspace: "/elsewhere"
        )
        let result = compileSeatbeltRequest(
            plan: tree.contained, command: trueCommand, facts: facts
        )
        guard case .failure(let error) = result else {
            Issue.record("retargeted workspace must refuse")
            return
        }
        #expect(error == .workspacePathUnresolvable)
    }

    @Test func compileSeatbeltRequest_observedPlanIsBackendMismatch() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let facts = cannedFacts(workspacePath: tree.workspaceURL.path)
        let result = compileSeatbeltRequest(
            plan: tree.observed, command: trueCommand, facts: facts
        )
        guard case .failure(let error) = result else {
            Issue.record("seatbelt launch for an observed plan must refuse")
            return
        }
        #expect(error == .backendMismatch)
    }

    @Test func compileSeatbeltRequest_carriesAgentBinGrants() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        var facts = cannedFacts(workspacePath: tree.workspaceURL.path)
        facts.agentBin = AgentBinResolution(
            directory: "/opt/rv/agent-bin",
            executables: ["/opt/rv/agent-bin/agent"],
            trees: ["/opt/rv/agent-support"],
            credentials: ["/Users/test/.codex/auth.json"]
        )
        let request = try compileSeatbeltRequest(
            plan: tree.contained, command: trueCommand, facts: facts
        ).get()
        let profile = try #require(request.seatbeltProfile)
        #expect(profile.source.contains("(literal \"/opt/rv/agent-bin/agent\")"))
        #expect(profile.source.contains("(subpath \"/opt/rv/agent-support\")"))
        #expect(profile.source.contains("(literal \"/Users/test/.codex/auth.json\")"))
    }

    @Test func resolveThenCompile_matchesPrepareSeatbelt() throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }
        let facts = try resolveSeatbeltFacts(tree.contained, trueCommand).get()
        // Strict POSIX realpath (`/tmp` → `/private/tmp`), not the URL form.
        let resolved = posixRealpath(tree.workspaceURL.path) ?? tree.workspaceURL.path
        #expect(facts.resolvedWorkspace == resolved)
        let compiled = try compileSeatbeltRequest(
            plan: tree.contained, command: trueCommand, facts: facts
        ).get()
        let prepared = try prepareSeatbelt(tree.contained, trueCommand).get()
        #expect(compiled.family == .seatbelt)
        #expect(compiled.seatbeltProfile?.workspacePath == resolved)
        #expect(compiled.seatbeltProfile?.source == prepared.seatbeltProfile?.source)
    }

    @Test func unavailable_prepare_contained_returnsBackendUnavailable() throws {
        let workspace = try requireWorkspace("/workspace")
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .contained, workspace: workspace)
        )
        let result = IsolationBackends.unavailable().prepare(plan, trueCommand)
        switch result {
        case .success(let request):
            switch request.plan.mode {
            case .observed:
                Issue.record("unavailable contained prepare must not succeed as observed")
            case .mediated:
                Issue.record("unavailable contained prepare must not succeed as mediated")
            case .contained:
                Issue.record("unavailable contained prepare must not return a contained request")
            }
        case .failure(let error):
            switch error {
            case .backendUnavailable:
                break
            case .backendMismatch,
                .workspaceMustBeAbsolute,
                .workspaceDoesNotExist,
                .workspacePathUnresolvable,
                .workspacePathUnsafe,
                .workspaceContainsInodeAlias, .workspaceInodeBoundaryFailed,
                .containedGuaranteesUnsupported,
                .profileNotApplicable,
                .processSpawnFailed,
                .commandContainsNUL,
                .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
                Issue.record("unavailable contained prepare must be backendUnavailable, got \(error)")
            }
        }
    }

    @Test func unavailable_prepareAndRun_observed_establishesObservedFamilyNone_withoutSandboxExec()
        throws
    {
        let workspace = try requireWorkspace("/workspace")
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .observed, workspace: workspace)
        )
        let backend = IsolationBackends.unavailable()
        switch backend.prepare(plan, trueCommand) {
        case .success(let request):
            #expect(request.family == .none)
            #expect(request.seatbeltProfile == nil)
            #expect(request.launchExecutable == trueCommand.executable)
            #expect(request.launchExecutable.contains("sandbox-exec") == false)
            switch request.plan.mode {
            case .observed:
                break
            case .mediated:
                Issue.record("observed prepare must not be mediated")
            case .contained:
                Issue.record("observed prepare must not be contained")
            }
            switch backend.run(request) {
            case .success(let result):
                #expect(result.established == .observed)
                #expect(result.session == nil)
                #expect(result.exitStatus == 0)
            case .failure(let error):
                recordUnexpectedApplyError(error, expected: "established observed run")
            }
        case .failure(let error):
            recordUnexpectedApplyError(error, expected: "prepared observed request")
        }
    }

    @Test func unavailable_prepareAndRun_mediated_establishesMediatedFamilyNone() throws {
        let workspace = try requireWorkspace("/workspace")
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .mediated, workspace: workspace)
        )
        let backend = IsolationBackends.unavailable()
        switch backend.prepare(plan, trueCommand) {
        case .success(let request):
            #expect(request.family == .none)
            #expect(request.seatbeltProfile == nil)
            #expect(request.launchExecutable.contains("sandbox-exec") == false)
            switch request.plan.mode {
            case .mediated:
                break
            case .observed:
                Issue.record("mediated prepare must not be observed")
            case .contained:
                Issue.record("mediated prepare must not be contained")
            }
            switch backend.run(request) {
            case .success(let result):
                #expect(result.established == .mediated)
                #expect(result.session == nil)
                #expect(result.exitStatus == 0)
            case .failure(let error):
                recordUnexpectedApplyError(error, expected: "established mediated run")
            }
        case .failure(let error):
            recordUnexpectedApplyError(error, expected: "prepared mediated request")
        }
    }

    @Test func seatbelt_prepare_contained_relativeWorkspace_returnsWorkspaceMustBeAbsolute() throws {
        let workspace = try requireWorkspace("repo")
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .contained, workspace: workspace)
        )
        let result = IsolationBackends.seatbelt().prepare(plan, trueCommand)
        switch result {
        case .success:
            Issue.record("relative contained workspace must not prepare")
        case .failure(let error):
            switch error {
            case .workspaceMustBeAbsolute:
                break
            case .backendUnavailable,
                .backendMismatch,
                .workspaceDoesNotExist,
                .workspacePathUnresolvable,
                .workspacePathUnsafe,
                .workspaceContainsInodeAlias, .workspaceInodeBoundaryFailed,
                .containedGuaranteesUnsupported,
                .profileNotApplicable,
                .processSpawnFailed,
                .commandContainsNUL,
                .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
                Issue.record("relative workspace must be workspaceMustBeAbsolute, got \(error)")
            }
        }
    }

    @Test func seatbelt_prepare_contained_missingDirectory_returnsWorkspaceDoesNotExist() throws {
        let missing = "/no/such/rv-isolation-workspace-\(UUID().uuidString)"
        let workspace = try requireWorkspace(missing)
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .contained, workspace: workspace)
        )
        let result = IsolationBackends.seatbelt().prepare(plan, trueCommand)
        switch result {
        case .success:
            Issue.record("missing contained workspace must not prepare")
        case .failure(let error):
            switch error {
            case .workspaceDoesNotExist:
                break
            case .backendUnavailable,
                .backendMismatch,
                .workspaceMustBeAbsolute,
                .workspacePathUnresolvable,
                .workspacePathUnsafe,
                .workspaceContainsInodeAlias, .workspaceInodeBoundaryFailed,
                .containedGuaranteesUnsupported,
                .profileNotApplicable,
                .processSpawnFailed,
                .commandContainsNUL,
                .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
                Issue.record("missing directory must be workspaceDoesNotExist, got \(error)")
            }
        }
    }

    @Test func isolationBackendFamily_hasExactlyNoneSeatbeltAndLandlock() {
        let families: [IsolationBackendFamily] = [.none, .seatbelt, .landlock]
        for family in families {
            switch family {
            case .none:
                break
            case .seatbelt:
                break
            case .landlock:
                break
            case .microvm:
                Issue.record("must not establish a micro-VM")
            }
        }
    }

    @Test func isolatedCommand_rejectsEmptyAndRelativeExecutable() {
        #expect(IsolatedCommand(executable: "") == nil)
        #expect(IsolatedCommand(executable: "touch") == nil)
        #expect(IsolatedCommand(executable: "/usr/bin/true") != nil)
        switch IsolatedCommand.make(executable: "/usr/bin/true") {
        case .success(let command):
            #expect(command.executable == "/usr/bin/true")
        case .failure(let error):
            recordUnexpectedApplyError(error, expected: "absolute IsolatedCommand.make")
        }
        switch IsolatedCommand.make(executable: "touch") {
        case .success:
            Issue.record("relative IsolatedCommand.make must fail")
        case .failure(let error):
            switch error {
            case .commandContainsNUL:
                Issue.record("unexpected NUL command rejection")
            case .commandExecutableMustBeAbsolute:
                break
            case .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
                Issue.record("relative command must be commandExecutableMustBeAbsolute, got \(error)")
            case .backendUnavailable,
                .backendMismatch,
                .workspaceMustBeAbsolute,
                .workspaceDoesNotExist,
                .workspacePathUnresolvable,
                .workspacePathUnsafe,
                .workspaceContainsInodeAlias, .workspaceInodeBoundaryFailed,
                .containedGuaranteesUnsupported,
                .profileNotApplicable,
                .processSpawnFailed:
                Issue.record("relative command must be commandExecutableMustBeAbsolute, got \(error)")
            }
        }
    }

    @Test func apply_observedAndMediated_doNotRequireCallerToPickUnavailable() async throws {
        let workspace = try requireWorkspace("/workspace")
        let observed = try requirePlan(
            IsolationCompileRequest(requested: .observed, workspace: workspace)
        )
        let mediated = try requirePlan(
            IsolationCompileRequest(requested: .mediated, workspace: workspace)
        )
        switch await IsolationBackends.applyOffPool(observed, command: trueCommand) {
        case .success(let result):
            #expect(result.established == .observed)
            #expect(result.session == nil)
            #expect(result.exitStatus == 0)
        case .failure(let error):
            recordUnexpectedApplyError(error, expected: "apply observed without picking a factory")
        }
        switch await IsolationBackends.applyOffPool(mediated, command: trueCommand) {
        case .success(let result):
            #expect(result.established == .mediated)
            #expect(result.session == nil)
            #expect(result.exitStatus == 0)
        case .failure(let error):
            recordUnexpectedApplyError(error, expected: "apply mediated without picking a factory")
        }
    }

    @Test func apply_contained_withoutUsableWorkspaceOrBackend_failsClosed() async throws {
        let missing = "/no/such/rv-isolation-apply-\(UUID().uuidString)"
        let workspace = try requireWorkspace(missing)
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .contained, workspace: workspace)
        )
        switch await IsolationBackends.applyOffPool(plan, command: trueCommand) {
        case .success:
            Issue.record("contained apply without a usable workspace/backend must fail closed")
        case .failure(let error):
            #if os(macOS)
            switch error {
            case .workspaceDoesNotExist:
                break
            case .backendUnavailable,
                .backendMismatch,
                .workspaceMustBeAbsolute,
                .workspacePathUnresolvable,
                .workspacePathUnsafe,
                .workspaceContainsInodeAlias, .workspaceInodeBoundaryFailed,
                .containedGuaranteesUnsupported,
                .profileNotApplicable,
                .processSpawnFailed,
                .commandContainsNUL,
                .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
                Issue.record(
                    "Darwin contained apply of a missing workspace must be workspaceDoesNotExist, got \(error)"
                )
            }
            #elseif os(Linux)
            switch error {
            case .workspaceDoesNotExist:
                break
            case .backendUnavailable,
                .backendMismatch,
                .workspaceMustBeAbsolute,
                .workspacePathUnresolvable,
                .workspacePathUnsafe,
                .workspaceContainsInodeAlias, .workspaceInodeBoundaryFailed,
                .containedGuaranteesUnsupported,
                .profileNotApplicable,
                .processSpawnFailed,
                .commandContainsNUL,
                .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
                Issue.record(
                    "Linux contained apply of a missing workspace must be workspaceDoesNotExist, got \(error)"
                )
            }
            #else
            switch error {
            case .backendUnavailable:
                break
            case .backendMismatch,
                .workspaceMustBeAbsolute,
                .workspaceDoesNotExist,
                .workspacePathUnresolvable,
                .workspacePathUnsafe,
                .workspaceContainsInodeAlias, .workspaceInodeBoundaryFailed,
                .containedGuaranteesUnsupported,
                .profileNotApplicable,
                .processSpawnFailed,
                .commandContainsNUL,
                .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
                Issue.record(
                    "non-Darwin contained apply must be backendUnavailable, got \(error)"
                )
            }
            #endif
        }
    }

    @Test func seatbelt_prepare_observed_returnsProfileNotApplicable() throws {
        let workspace = try requireWorkspace("/workspace")
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .observed, workspace: workspace)
        )
        switch IsolationBackends.seatbelt().prepare(plan, trueCommand) {
        case .success:
            Issue.record("seatbelt prepare of observed must not succeed")
        case .failure(let error):
            switch error {
            case .profileNotApplicable:
                break
            case .backendUnavailable,
                .backendMismatch,
                .workspaceMustBeAbsolute,
                .workspaceDoesNotExist,
                .workspacePathUnresolvable,
                .workspacePathUnsafe,
                .workspaceContainsInodeAlias, .workspaceInodeBoundaryFailed,
                .containedGuaranteesUnsupported,
                .processSpawnFailed,
                .commandContainsNUL,
                .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
                Issue.record("seatbelt observed prepare must be profileNotApplicable, got \(error)")
            }
        }
    }

    @Test func compileSeatbeltProfile_filesystemRoot_returnsWorkspacePathUnsafe() throws {
        let workspace = try requireWorkspace("/")
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .contained, workspace: workspace)
        )
        switch compileSeatbeltProfile(plan) {
        case .success:
            Issue.record("filesystem-root workspace must not compile a Seatbelt profile")
        case .failure(let error):
            switch error {
            case .workspacePathUnsafe:
                break
            case .backendUnavailable,
                .backendMismatch,
                .workspaceMustBeAbsolute,
                .workspaceDoesNotExist,
                .workspacePathUnresolvable,
                .workspaceContainsInodeAlias, .workspaceInodeBoundaryFailed,
                .containedGuaranteesUnsupported,
                .profileNotApplicable,
                .processSpawnFailed,
                .commandContainsNUL,
                .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
                Issue.record("filesystem-root workspace must be workspacePathUnsafe, got \(error)")
            }
        }
    }

    @Test func compileSeatbeltProfile_newlineWorkspace_returnsWorkspacePathUnsafe() throws {
        let workspace = try requireWorkspace("/workspace\noutside")
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .contained, workspace: workspace)
        )
        switch compileSeatbeltProfile(plan) {
        case .success:
            Issue.record("newline workspace must not compile a Seatbelt profile")
        case .failure(let error):
            switch error {
            case .workspacePathUnsafe:
                break
            case .backendUnavailable,
                .backendMismatch,
                .workspaceMustBeAbsolute,
                .workspaceDoesNotExist,
                .workspacePathUnresolvable,
                .workspaceContainsInodeAlias, .workspaceInodeBoundaryFailed,
                .containedGuaranteesUnsupported,
                .profileNotApplicable,
                .processSpawnFailed,
                .commandContainsNUL,
                .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
                Issue.record("newline workspace must be workspacePathUnsafe, got \(error)")
            }
        }
    }

    @Test func rejectWorkspaceInodeAlias_unreadableDirectory_refusesHiddenAlias() throws {
        let tree = try ContainmentTree()
        let blocked = tree.workspaceURL.appendingPathComponent("blocked", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: blocked.path
            )
            tree.tearDown()
        }
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        let outside = tree.siblingURL.appendingPathComponent("source")
        try Data("original".utf8).write(to: outside)
        try FileManager.default.linkItem(at: outside, to: blocked.appendingPathComponent("alias"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        let root = try #require(posixRealpath(tree.workspaceURL.path))
        switch rejectWorkspaceInodeAlias(root) {
        case .failure(.workspaceContainsInodeAlias):
            break
        case .success:
            Issue.record("an unreadable directory must refuse the alias scan")
        case .failure(let error):
            Issue.record("expected workspaceContainsInodeAlias, got \(error)")
        }
        #expect(try String(contentsOf: outside, encoding: .utf8) == "original")
    }

    @Test func rejectWorkspaceInodeAlias_unreadableUserFilesystemMetadataDirectoryRefuses() throws {
        guard getuid() != 0 else {
            Issue.record("unreadable-dir refusal is unverifiable as root; rerun unprivileged")
            return
        }
        let tree = try ContainmentTree()
        let metadata = tree.workspaceURL.appendingPathComponent(".fseventsd", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: metadata.path
            )
            tree.tearDown()
        }
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: metadata.path)
        let root = try #require(posixRealpath(tree.workspaceURL.path))
        switch rejectWorkspaceInodeAlias(root) {
        case .failure(.workspaceContainsInodeAlias):
            break
        case .success:
            Issue.record("a user-owned reserved-name directory must not bypass the alias scan")
        case .failure(let error):
            Issue.record("expected workspaceContainsInodeAlias, got \(error)")
        }
    }

    @Test func seatbelt_prepare_launchArguments_areSandboxExecProfileAndInnerArgv() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-isolation-launch-argv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try requireWorkspace(root.resolvingSymlinksInPath().path)
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .contained, workspace: workspace)
        )
        switch IsolationBackends.seatbelt().prepare(plan, trueCommand) {
        case .success(let request):
            #expect(request.launchExecutable == IsolationBackends.sandboxExecPath)
            #expect(request.launchExecutable.contains("sandbox-exec"))
            guard let profile = request.seatbeltProfile else {
                Issue.record("seatbelt prepare must attach a profile")
                return
            }
            #expect(request.launchArguments == ["-p", profile.source, trueCommand.executable])
        case .failure(let error):
            recordUnexpectedApplyError(error, expected: "prepared seatbelt launch argv")
        }
    }

    @Test func platform_family_isSeatbeltOnDarwin_landlockOnLinux() throws {
        let backend = IsolationBackends.platform()
        #if os(macOS)
        switch backend.family {
        case .seatbelt:
            break
        case .none:
            Issue.record("Darwin platform() must be family seatbelt")
        case .landlock:
            Issue.record("Darwin platform() must be family seatbelt, not landlock")
        case .microvm:
            Issue.record("must not establish a micro-VM")
        }
        #elseif os(Linux)
        switch backend.family {
        case .landlock:
            break
        case .none:
            Issue.record("Linux platform() must be family landlock")
        case .seatbelt:
            Issue.record("Linux platform() must be family landlock, not seatbelt")
        case .microvm:
            Issue.record("Linux platform() must be family landlock, not microvm")
        }
        #else
        switch backend.family {
        case .none:
            break
        case .seatbelt:
            Issue.record("unknown platform() must be family none")
        case .landlock:
            Issue.record("unknown platform() must be family none, not landlock")
        case .microvm:
            Issue.record("unknown platform() must be family none, not microvm")
        }
        let workspace = try requireWorkspace("/workspace")
        let plan = try requirePlan(
            IsolationCompileRequest(requested: .contained, workspace: workspace)
        )
        switch backend.prepare(plan, trueCommand) {
        case .success:
            Issue.record("unknown platform() contained prepare must fail closed")
        case .failure(let error):
            switch error {
            case .backendUnavailable:
                break
            case .backendMismatch,
                .workspaceMustBeAbsolute,
                .workspaceDoesNotExist,
                .workspacePathUnresolvable,
                .workspacePathUnsafe,
                .workspaceContainsInodeAlias, .workspaceInodeBoundaryFailed,
                .containedGuaranteesUnsupported,
                .profileNotApplicable,
                .processSpawnFailed,
                .commandContainsNUL,
                .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
                Issue.record(
                    "unknown platform() contained must be backendUnavailable, got \(error)"
                )
            }
        }
        #endif
    }

    // apply / prepare / run do not call AgentAuthorization.decide — Isolation
    // apply consumes IsolationPlan only. Verification: `rg` over Sources/RVIsolation.

    @Test func isolationApply_operatorProbe_printsEstablishedModes() async throws {
        let fixture = try await ProbeFixture()
        defer { fixture.tearDown() }

        print(probeLine(requested: .contained, result: fixture.containedInside))
        print(probeLine(requested: .contained, result: fixture.containedOutside))
        print(probeLine(requested: .contained, result: fixture.containedChildOutside))
        print(probeLine(requested: .observed, result: fixture.observedOutside))
        print(probeLine(requested: .contained, result: fixture.containedUnavailable))

        // The probe lines above are for operators; these assertions pin the
        // established-mode contract the test is named for. Whether the
        // outside writes land is NOT asserted: the probe root lives under
        // the system temp dir, which the profile deliberately grants for
        // tooling scratch, so outside writes succeed by design.
        #expect(fixture.containedUnavailable == .failure(.backendUnavailable))
        switch fixture.observedOutside {
        case .success(let run):
            #expect(run.established == .observed)
            #expect(run.exitStatus == 0)
        case .failure(let error):
            Issue.record("observed write must succeed, got \(error)")
        }
        #expect(FileManager.default.fileExists(atPath: fixture.observedOutsidePath))
        #if os(macOS)
        for (label, result) in [
            ("inside", fixture.containedInside),
            ("outside", fixture.containedOutside),
            ("child-outside", fixture.containedChildOutside),
        ] {
            switch result {
            case .success(let run):
                switch run.established {
                case .seatbelt:
                    break
                case .observed, .mediated:
                    Issue.record("contained \(label) must establish seatbelt")
                case .microvm:
                    Issue.record("must not establish a micro-VM")
                }
            case .failure(let error):
                Issue.record("contained \(label) must run, got \(error)")
            }
        }
        #expect(FileManager.default.fileExists(atPath: fixture.insidePath))
        #else
        for (label, result) in [
            ("inside", fixture.containedInside),
            ("outside", fixture.containedOutside),
            ("child-outside", fixture.containedChildOutside),
        ] {
            guard case .failure = result else {
                Issue.record("Linux has no contained backend; \(label) prepare must fail")
                continue
            }
        }
        #expect(FileManager.default.fileExists(atPath: fixture.insidePath) == false)
        #endif
    }
}

private let trueCommand = IsolatedCommand(executable: "/usr/bin/true")!

private func cannedFacts(workspacePath: String, resolvedWorkspace: String? = nil) -> SeatbeltLaunchFacts {
    SeatbeltLaunchFacts(
        base: SeatbeltProfile(source: "(version 1)\n(deny default)", workspacePath: workspacePath),
        executableRealpath: nil,
        resources: nil,
        canonical: CanonicalResources(targets: [], readFiles: [], readTrees: [], writeTrees: []),
        agentBin: nil,
        resolvedWorkspace: resolvedWorkspace ?? workspacePath,
        productive: ProductiveWorkspaceResolution()
    )
}

private func requireWorkspace(_ path: String) throws -> WorkingDirectory {
    try #require(WorkingDirectory(validating: path))
}

private func requireRepositoryRoot(_ path: String) throws -> RepositoryRoot {
    try #require(RepositoryRoot(validating: path))
}

private func requirePlan(_ request: IsolationCompileRequest) throws -> IsolationPlan {
    switch compileIsolationPlan(request) {
    case .success(let plan):
        return plan
    case .failure(let error):
        switch error {
        case .containedRequiresWorkspace:
            Issue.record("fixture compile must not fail containedRequiresWorkspace")
            throw error
        case .notContainedRequest:
            Issue.record("fixture compile must not fail notContainedRequest")
            throw error
        }
    }
}

private func resolvedWorkspacePath(_ workspace: WorkingDirectory) -> String {
    URL(fileURLWithPath: workspace.rawValue).resolvingSymlinksInPath().path
}

private func escapeSBPL(_ path: String) -> String {
    path.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
}

private func expectProfileNotApplicable(
    _ result: Result<SeatbeltProfile, IsolationApplyError>,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    switch result {
    case .success:
        Issue.record(
            "observed/mediated compileSeatbeltProfile must be profileNotApplicable",
            sourceLocation: sourceLocation
        )
    case .failure(let error):
        switch error {
        case .profileNotApplicable:
            break
        case .backendUnavailable,
            .backendMismatch,
            .workspaceMustBeAbsolute,
            .workspaceDoesNotExist,
            .workspacePathUnresolvable,
            .workspacePathUnsafe,
            .workspaceContainsInodeAlias, .workspaceInodeBoundaryFailed,
            .containedGuaranteesUnsupported,
            .processSpawnFailed,
            .commandContainsNUL,
            .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
            Issue.record(
                "observed/mediated profile compile must be profileNotApplicable, got \(error)",
                sourceLocation: sourceLocation
            )
        }
    }
}

private func recordUnexpectedApplyError(
    _ error: IsolationApplyError,
    expected: String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    switch error {
    case .backendUnavailable:
        Issue.record("expected \(expected), got backendUnavailable", sourceLocation: sourceLocation)
    case .backendMismatch:
        Issue.record("expected \(expected), got backendMismatch", sourceLocation: sourceLocation)
    case .workspaceMustBeAbsolute:
        Issue.record("expected \(expected), got workspaceMustBeAbsolute", sourceLocation: sourceLocation)
    case .workspaceDoesNotExist:
        Issue.record("expected \(expected), got workspaceDoesNotExist", sourceLocation: sourceLocation)
    case .workspacePathUnresolvable:
        Issue.record(
            "expected \(expected), got workspacePathUnresolvable",
            sourceLocation: sourceLocation
        )
    case .workspacePathUnsafe:
        Issue.record("expected \(expected), got workspacePathUnsafe", sourceLocation: sourceLocation)
    case .workspaceContainsInodeAlias:
        Issue.record("expected \(expected), got workspaceContainsInodeAlias", sourceLocation: sourceLocation)
    case .workspaceInodeBoundaryFailed:
        Issue.record("expected \(expected), got workspaceInodeBoundaryFailed", sourceLocation: sourceLocation)
    case .containedGuaranteesUnsupported:
        Issue.record(
            "expected \(expected), got containedGuaranteesUnsupported",
            sourceLocation: sourceLocation
        )
    case .profileNotApplicable:
        Issue.record("expected \(expected), got profileNotApplicable", sourceLocation: sourceLocation)
    case .processSpawnFailed:
        Issue.record("expected \(expected), got processSpawnFailed", sourceLocation: sourceLocation)
    case .commandContainsNUL:
        Issue.record("unexpected NUL command rejection")
    case .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved, .resourceStagingFailed:
        Issue.record(
            "expected \(expected), got commandExecutableMustBeAbsolute",
            sourceLocation: sourceLocation
        )
    }
}

private struct ProbeFixture {
    let containedInside: Result<IsolatedRunResult, IsolationApplyError>
    let containedOutside: Result<IsolatedRunResult, IsolationApplyError>
    let containedChildOutside: Result<IsolatedRunResult, IsolationApplyError>
    let observedOutside: Result<IsolatedRunResult, IsolationApplyError>
    let containedUnavailable: Result<IsolatedRunResult, IsolationApplyError>
    let insidePath: String
    let observedOutsidePath: String
    private let root: URL

    init() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-isolation-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspaceURL = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
        let resolvedWorkspace = workspaceURL.resolvingSymlinksInPath()
        let workspace = try requireWorkspace(resolvedWorkspace.path)
        let contained = try requirePlan(
            IsolationCompileRequest(requested: .contained, workspace: workspace)
        )
        let observed = try requirePlan(
            IsolationCompileRequest(requested: .observed, workspace: workspace)
        )
        let inside = resolvedWorkspace.appendingPathComponent("inside").path
        let outside = root.resolvingSymlinksInPath().appendingPathComponent("outside").path
        let childOutside = root.resolvingSymlinksInPath().appendingPathComponent("child-outside").path
        insidePath = inside
        observedOutsidePath = outside + "-observed"
        containedInside = await IsolationBackends.applyOffPool(contained, command: touchCommand(inside))
        containedOutside = await IsolationBackends.applyOffPool(contained, command: touchCommand(outside))
        containedChildOutside = await IsolationBackends.applyOffPool(
            contained,
            command: IsolatedCommand(
                executable: "/bin/sh",
                arguments: ["-c", "/usr/bin/touch \(childOutside)"]
            )!
        )
        observedOutside = await IsolationBackends.applyOffPool(
            observed,
            command: touchCommand(observedOutsidePath)
        )
        containedUnavailable = await IsolationBackends.unavailable().applyOffPool(
            contained,
            command: touchCommand(inside)
        )
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func touchCommand(_ path: String) -> IsolatedCommand {
    IsolatedCommand(executable: "/usr/bin/touch", arguments: [path])!
}

private func probeLine(
    requested: RequestedIsolation,
    result: Result<IsolatedRunResult, IsolationApplyError>
) -> String {
    let requestedLabel: String
    switch requested {
    case .observed:
        requestedLabel = "observed"
    case .mediated:
        requestedLabel = "mediated"
    case .contained:
        requestedLabel = "contained"
    }
    switch result {
    case .success(let run):
        let established: String
        let family: String
        switch run.established {
        case .observed:
            established = "observed"
            family = "none"
        case .mediated:
            established = "mediated"
            family = "none"
        case .seatbelt:
            established = "seatbelt"
            family = "seatbelt"
        case .microvm:
            established = "microvm"
            family = "microvm"
        }
        return
            "requested=\(requestedLabel) established=\(established) family=\(family) exit=\(run.exitStatus) error=none"
    case .failure(let error):
        return
            "requested=\(requestedLabel) established=none family=none exit=none error=\(describeError(error))"
    }
}

private func describeError(_ error: IsolationApplyError) -> String {
    switch error {
    case .backendUnavailable:
        return "backendUnavailable"
    case .backendMismatch:
        return "backendMismatch"
    case .workspaceMustBeAbsolute:
        return "workspaceMustBeAbsolute"
    case .workspaceDoesNotExist:
        return "workspaceDoesNotExist"
    case .workspacePathUnresolvable:
        return "workspacePathUnresolvable"
    case .workspacePathUnsafe:
        return "workspacePathUnsafe"
    case .workspaceContainsInodeAlias:
        return "workspaceContainsInodeAlias"
    case .workspaceInodeBoundaryFailed:
        return "workspaceInodeBoundaryFailed"
    case .containedGuaranteesUnsupported:
        return "containedGuaranteesUnsupported"
    case .profileNotApplicable:
        return "profileNotApplicable"
    case .resourceStagingFailed:
        return "resourceStagingFailed"
    case .processSpawnFailed:
        return "processSpawnFailed"
    case .commandContainsNUL:
        return "commandContainsNUL"
    case .commandExecutableMustBeAbsolute:
        return "commandExecutableMustBeAbsolute"
    case .sessionRecordFailed:
        return "sessionRecordFailed"
    case .seatbeltNotEstablished:
        return "seatbeltNotEstablished"
    case .lifetimeBoundaryFailed:
        return "lifetimeBoundaryFailed"
    case .cancelled:
        return "cancelled"
    case .workspaceUnresolved:
        return "workspaceUnresolved"
    }
}
