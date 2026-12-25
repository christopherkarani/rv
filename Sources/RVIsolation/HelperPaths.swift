#if os(macOS) || os(Linux)
import Foundation
import RVDomain
import RVIsolationCore

private let ptyClaimExecutableName = "rv-pty-claim"

/// Layouts where `release.sh` and `swift build` publish a helper.
/// The test runner's argv0 is the xctest inside `debug/`, not the host
/// binary. The host publishes helpers beside itself in `release-stage`
/// and in the release products directory.
private func helperPublishSuffixes(_ name: String) -> [String] {
    [
        name,
        "release/\(name)",
        "debug/\(name)",
        "release-stage/\(name)",
        ".build/release-stage/\(name)",
        ".build/debug/\(name)",
        ".build/release/\(name)",
    ]
}

/// Locate `rv-pty-claim`. Never an env override, never a relative argv0,
/// never a helper at or under the workspace. A missing helper fails the
/// PTY launch. There is no direct `sandbox-exec` fallback.
func resolvedPtyClaimPath(workspace: String) -> String? {
    resolvedHelperPath(named: ptyClaimExecutableName, workspace: workspace)
}

/// Locate an rv helper executable by the `rv-pty-claim` rules above.
func resolvedHelperPath(named name: String, workspace: String) -> String? {
    var seen = Set<String>()
    func consider(_ path: String) -> String? {
        guard seen.insert(path).inserted else { return nil }
        return usableHelperPath(path, named: name, workspacePath: workspace)
    }
    func considerDirectory(_ directory: URL) -> String? {
        for suffix in helperPublishSuffixes(name) {
            if let found = consider(directory.appendingPathComponent(suffix).path) {
                return found
            }
        }
        return nil
    }
    func walk(_ start: URL) -> String? {
        var directory = start
        for _ in 0..<8 {
            if let found = considerDirectory(directory) {
                return found
            }
            if let found = considerBuildTriples(directory, named: name, consider: consider) {
                return found
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }
        return nil
    }
    if let argv0 = CommandLine.arguments.first, IsolatedCommand.isAbsoluteExecutable(argv0) {
        if let found = walk(URL(fileURLWithPath: argv0).deletingLastPathComponent()) {
            return found
        }
    }
    for bundle in Bundle.allBundles {
        if let found = walk(bundle.bundleURL) {
            return found
        }
        if let executable = bundle.executableURL, let found = walk(executable.deletingLastPathComponent()) {
            return found
        }
    }
    // Checkout that compiled this file. An installed host finds the sibling
    // of argv0 first; this path is absent on a machine that does not have
    // the source tree.
    let compiled = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    return walk(compiled)
}

/// `<.build>/<triple>/{debug,release}/rv-pty-claim` and the swiftbuild
/// layout `<.build>/out/Products/Debug/rv-pty-claim`. The triple is not a
/// fixed name, so it is not in the suffix list.
private func considerBuildTriples(
    _ directory: URL,
    named name: String,
    consider: (String) -> String?
) -> String? {
    let build: URL
    if directory.lastPathComponent == ".build" {
        build = directory
    } else {
        build = directory.appendingPathComponent(".build", isDirectory: true)
    }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: build.path, isDirectory: &isDirectory),
        isDirectory.boolValue
    else {
        return nil
    }
    guard let children = try? FileManager.default.contentsOfDirectory(
        at: build,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
    ) else {
        return nil
    }
    for child in children {
        for config in ["debug", "release", "Debug", "Release"] {
            if let found = consider(
                child.appendingPathComponent(config, isDirectory: true)
                    .appendingPathComponent(name).path
            ) {
                return found
            }
            if let found = consider(
                child.appendingPathComponent("Products", isDirectory: true)
                    .appendingPathComponent(config, isDirectory: true)
                    .appendingPathComponent(name).path
            ) {
                return found
            }
        }
    }
    return nil
}

func usableHelperPath(_ path: String, named name: String, workspacePath: String) -> String? {
    guard IsolatedCommand.isAbsoluteExecutable(path) else { return nil }
    guard URL(fileURLWithPath: path).lastPathComponent == name else { return nil }
    guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
    guard let resolved = posixRealpath(path) else { return nil }
    guard IsolatedCommand.isAbsoluteExecutable(resolved),
        isFilesystemRoot(resolved) == false,
        URL(fileURLWithPath: resolved).lastPathComponent == name
    else {
        return nil
    }
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory)
    guard exists, isDirectory.boolValue == false else { return nil }
    // Same fail-closed rule as the Landlock exec check: a stopped
    // realpath leaves the workspace spelling's target unknown.
    let canonicalWorkspace: String
    switch posixRealpathRead(workspacePath) {
    case .path(let resolvedWorkspace):
        canonicalWorkspace = resolvedWorkspace
    case .stopped:
        return nil
    case .unresolved:
        canonicalWorkspace = workspacePath
    }
    if isFilesystemRoot(canonicalWorkspace)
        || isLookupInsideWorkspace(path, workspace: canonicalWorkspace)
        || isResolvedPath(resolved, atOrBeneath: canonicalWorkspace)
    {
        return nil
    }
    return resolved
}
#endif
