import Foundation
import enum RVDomain.PathText

/// Box-first plan 7.7: is this a project only a Mac can build? Then the
/// Linux micro-VM can't run it (no Xcode, no Apple SDKs, no simulators)
/// and `rv claude` takes the cage, saying why in one line.
///
/// Pure: it reads names the caller listed (the project's top folder and
/// the folders one level down) and, when there is one, the text of
/// `Package.swift`. `scan` is the file-system adapter.
public enum MacOnlyProject {
    /// What made the call, worded for the start line.
    public enum Evidence: Equatable, Sendable {
        /// An `.xcodeproj` or `.xcworkspace` (its name, relative).
        case xcodeProject(String)
        /// A Swift Playgrounds app or playground (`.swiftpm`, `.playground`).
        case playground(String)
        /// CocoaPods or Carthage: Apple-platform dependencies.
        case appleDependencies(String)
        /// XcodeGen or Tuist: a generated Xcode project.
        case generatedXcodeProject(String)
        /// `Package.swift` names an Apple platform other than macOS, or
        /// links an Apple framework.
        case applePackage(String)

        /// The reason, as the start line says it: "this is an Xcode
        /// project (App.xcodeproj)".
        public var reason: String {
            switch self {
            case .xcodeProject(let name): "this is an Xcode project (\(name))"
            case .playground(let name): "this is a Swift Playgrounds project (\(name))"
            case .appleDependencies(let name): "it uses Apple-platform dependencies (\(name))"
            case .generatedXcodeProject(let name): "it generates an Xcode project (\(name))"
            case .applePackage(let detail): "Package.swift \(detail)"
            }
        }
    }

    /// Folders never looked into: build output and dependencies can hold
    /// someone else's Xcode project (a vendored pod, a checkout).
    static let skippedFolders: Set<String> = [
        ".git", ".build", "build", "DerivedData", "node_modules", "Pods", "Carthage", "vendor", ".swiftpm",
    ]

    /// The first piece of evidence, or nil for a project that can run in
    /// the Linux box. `names` are paths relative to the project, top level
    /// and one level down (`App.xcodeproj`, `ios/Runner.xcworkspace`).
    /// Order is fixed so the same project always gives the same reason.
    public static func evidence(names: [String], packageManifest: String?) -> Evidence? {
        let sorted = names.sorted()
        if let name = sorted.first(where: { hasSuffix($0, ".xcworkspace") && isInsideXcodeProject($0) == false }) {
            return .xcodeProject(name)
        }
        if let name = sorted.first(where: { hasSuffix($0, ".xcodeproj") }) {
            return .xcodeProject(name)
        }
        if let name = sorted.first(where: { isBundle($0, ".swiftpm") || isBundle($0, ".playground") }) {
            return .playground(name)
        }
        for marker in ["Podfile", "Cartfile"] where sorted.contains(marker) {
            return .appleDependencies(marker)
        }
        for marker in ["project.yml", "Project.swift", "Tuist"] where sorted.contains(marker) {
            return .generatedXcodeProject(marker)
        }
        if let manifest = packageManifest, let detail = applePackageDetail(manifest) {
            return .applePackage(detail)
        }
        return nil
    }

    /// Why a `Package.swift` is Apple-only, or nil. A package that names
    /// only `.macOS` is NOT taken as Mac-only: a minimum macOS version is
    /// how cross-platform packages (rv itself) say which Macs they support,
    /// and they still build on Linux. An iOS, tvOS, watchOS, visionOS or
    /// Mac Catalyst platform, or a linked Apple framework, is the signal,
    /// unless the manifest also names Linux (`.linux`, `os(Linux)`): then
    /// it says it builds there too and the Linux box can try.
    static func applePackageDetail(_ manifest: String) -> String? {
        let code = manifest.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> Substring in
                guard let comment = line.range(of: "//") else { return line[...] }
                return line[..<comment.lowerBound]
            }
            .joined(separator: "\n")
        if code.lowercased().contains("linux") { return nil }
        for (token, name) in [
            (".iOS(", "iOS"), (".tvOS(", "tvOS"), (".watchOS(", "watchOS"),
            (".visionOS(", "visionOS"), (".macCatalyst(", "Mac Catalyst"),
        ] where code.contains(token) {
            return "targets \(name)"
        }
        if code.contains(".linkedFramework(") { return "links an Apple framework" }
        return nil
    }

    /// `App.swiftpm`, not the bare `.swiftpm` folder SwiftPM and Xcode
    /// keep inside every Swift package (workspace settings): a playground
    /// bundle has a name before its extension.
    private static func isBundle(_ path: String, _ suffix: String) -> Bool {
        let last = PathText.lastComponent(path)
        return hasSuffix(last, suffix) && last.utf8.count > suffix.utf8.count
    }

    private static func hasSuffix(_ path: String, _ suffix: String) -> Bool {
        path.lowercased().hasSuffix(suffix.lowercased())
    }

    /// `App.xcodeproj/project.xcworkspace` is part of the project, not a
    /// workspace of its own (it only shows up if a caller lists deeper).
    private static func isInsideXcodeProject(_ path: String) -> Bool {
        path.lowercased().contains(".xcodeproj/")
    }
}

extension MacOnlyProject {
    /// Lists `project`'s top level and one level down (skipping
    /// `skippedFolders` and hidden folders) and reads `Package.swift` when
    /// there is one, capped at 256 KB. Nil evidence on any read error: the
    /// caller's default wall stands.
    public static func scan(project: URL) -> Evidence? {
        let manager = FileManager.default
        guard let top = try? manager.contentsOfDirectory(atPath: project.path) else { return nil }
        var names = top
        for name in top where skippedFolders.contains(name) == false && name.hasPrefix(".") == false {
            let folder = project.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue,
                name.lowercased().hasSuffix(".xcodeproj") == false,
                name.lowercased().hasSuffix(".xcworkspace") == false,
                let inner = try? manager.contentsOfDirectory(atPath: folder.path)
            else { continue }
            names += inner.prefix(500).map { "\(name)/\($0)" }
        }
        var manifest: String?
        let package = project.appendingPathComponent("Package.swift")
        if let handle = try? FileHandle(forReadingFrom: package) {
            defer { try? handle.close() }
            if let data = try? handle.read(upToCount: 256 * 1024) {
                manifest = String(decoding: data, as: UTF8.self)
            }
        }
        return evidence(names: names, packageManifest: manifest)
    }
}
