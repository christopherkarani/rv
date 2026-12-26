import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVSecrets
import RVTheme

/// Where on this Mac keys sit in plain files: projects' `.env` files, the
/// shell's startup files and apps' MCP settings (approved page, 21 Dec
/// 2026). Reads only; values stay in memory and print as nothing.
enum KeyFind {
    enum Place: Equatable, Hashable, Sendable {
        case project(root: String, file: String)
        case shell(String)
        case app(String)
    }

    /// One value in one file.
    struct Sighting: Equatable, Sendable {
        var name: String
        var value: FoundKeyValue
        var place: Place
        var file: URL
    }

    struct Scan: Equatable, Sendable {
        var sightings: [Sighting] = []
        var projects = 0
        /// The walk stopped before it saw every folder.
        var partial = false
    }

    // MARK: Looking

    static let maximumFolders = 20_000
    static let depth = 5
    /// Never opened: large, not the person's own code, or folders macOS
    /// asks about each time a program looks inside.
    static let skipped: Set<String> = [
        "Library", "Applications", "Movies", "Music", "Pictures", "Public", "Downloads", "Desktop", "Documents",
        "node_modules", "vendor", "Pods", "DerivedData", "build", "dist", "target", "venv", "__pycache__",
    ]

    /// The projects under `home`, the ones rv has seen, and the one `here`
    /// is in: each folder with a `.git` or a `.env`.
    static func projects(home: URL, here: URL, seen: [String]) -> (roots: [URL], partial: Bool) {
        let files = FileManager.default
        var roots: [String: URL] = [:]
        func add(_ url: URL) { roots[url.standardizedFileURL.path] = url.standardizedFileURL }
        for path in seen where files.fileExists(atPath: path) { add(URL(fileURLWithPath: path, isDirectory: true)) }
        switch ProjectKeys.find(from: here, home: home) {
        case .found(let project): add(project.root)
        case .unreadable(let file, _): add(file.deletingLastPathComponent())
        case .none: if let root = ProjectKeys.unlistedRoot(from: here, home: home) { add(root) }
        }
        var folders = 0
        var queue: [(url: URL, depth: Int)] = [(home, 0)]
        while queue.isEmpty == false {
            let (folder, level) = queue.removeFirst()
            guard folders < maximumFolders else { return (roots.keys.sorted().compactMap { roots[$0] }, true) }
            folders += 1
            guard let names = try? files.contentsOfDirectory(atPath: folder.path) else { continue }
            if level > 0, names.contains(".git") || names.contains(where: { ProjectEnvFiles.names.contains($0) }) { add(folder) }
            guard level < depth else { continue }
            for name in names.sorted() where name.hasPrefix(".") == false && skipped.contains(name) == false {
                let child = folder.appendingPathComponent(name, isDirectory: true)
                guard (try? files.attributesOfItem(atPath: child.path))?[.type] as? FileAttributeType == .typeDirectory else { continue }
                queue.append((child, level + 1))
            }
        }
        return (roots.keys.sorted().compactMap { roots[$0] }, false)
    }

    static func scan(home: URL, roots: [URL], partial: Bool, shellFiles: [URL], entries: [MCPHostEntry]) -> Scan {
        var scan = Scan(projects: roots.count, partial: partial)
        for root in roots {
            for found in ProjectEnvFiles.keys(in: root) {
                scan.sightings.append(Sighting(
                    name: found.name, value: found.value, place: .project(root: root.path, file: found.file.lastPathComponent),
                    file: found.file))
            }
        }
        for file in shellFiles {
            guard let data = KeyScanSources.readSmall(file) else { continue }
            for export in KeyScan.exports(in: String(decoding: data, as: UTF8.self)) {
                guard let literal = export.literal,
                    MCPRedaction.isSecretName(export.name) || KeyBook.find(export.name) != nil
                else { continue }
                scan.sightings.append(Sighting(
                    name: export.name, value: FoundKeyValue(literal),
                    place: .shell(KeyScanSources.displayPath(file, home: home)), file: file))
            }
        }
        for entry in entries where entry.isDisabled == false {
            for (name, value) in entry.environment.sorted(by: { $0.key < $1.key })
            where SecretsConfiguration.isVariableName(name) && MCPRedaction.isSecretName(name) && KeyScan.isRealValue(value)
                && value.contains("$") == false
            {
                scan.sightings.append(Sighting(
                    name: name, value: FoundKeyValue(value), place: .app(entry.host.displayName),
                    file: URL(fileURLWithPath: entry.configPath)))
            }
        }
        return scan
    }

    // MARK: What to keep

    /// One key rv would keep: its value, the name it goes under, and every
    /// place it was seen.
    struct Offer: Equatable, Sendable {
        var target: KeyAddRun.Target
        var value: FoundKeyValue
        var places: [Place]
        var title: String { target.service.title + (target.isLive ? " live" : "") }
    }

    struct Plan: Equatable, Sendable {
        var offers: [Offer] = []
        /// Values rv keeps already that a file still holds.
        var kept: [Sighting] = []
        /// A second value for a name rv keeps or offers already: the
        /// person has to say which is right.
        var differs: [Sighting] = []
    }

    /// `values` is what rv keeps now, by name.
    static func plan(_ scan: Scan, kept: [SecretDefinition], values: [String: Data]) -> Plan {
        var plan = Plan()
        var known = kept
        for sighting in scan.sightings {
            if values.contains(where: { $0.value == sighting.value.bytes }) {
                plan.kept.append(sighting)
                continue
            }
            if let index = plan.offers.firstIndex(where: { $0.value == sighting.value }) {
                if plan.offers[index].places.contains(sighting.place) == false { plan.offers[index].places.append(sighting.place) }
                continue
            }
            let text = String(decoding: sighting.value.bytes, as: UTF8.self)
            let service = KeyBook.service(named: sighting.name)
            let live = KeyPair.saysLive(text) == true && KeyPair.isLive(sighting.name) == false
            let target = KeyAddRun.target(text, service: service, named: live ? nil : sighting.name, kept: known)
            guard let definition = target.definition else {
                plan.differs.append(sighting)
                continue
            }
            // The next value under this name differs from this one.
            known.append(SecretDefinition(
                name: target.name, source: .keychain(service: SecretKeychain.service, account: target.name), delivery: delivery(definition)))
            plan.offers.append(Offer(target: target, value: sighting.value, places: [sighting.place]))
        }
        return plan
    }

    /// Enough of `definition` for the next key to see which address
    /// variables are taken.
    private static func delivery(_ definition: SecretsRun.Definition) -> SecretDelivery {
        guard case .gateway(let upstream, let baseURLEnv, _, _, _, _) = definition, let url = URL(string: upstream) else { return .environment }
        return .gateway(SecretGatewayBinding(upstream: url, baseURLEnv: baseURLEnv))
    }

    // MARK: Words

    static func shown(_ place: Place) -> String {
        switch place {
        case .project(let root, let file): KeysBoard.field(URL(fileURLWithPath: root).lastPathComponent) + "/" + KeysBoard.field(file)
        case .shell(let path): KeysBoard.field(path)
        case .app(let app): KeysBoard.field(MCPAddServerText.possessive(app)) + " settings"
        }
    }

    /// `14 projects, shell files, app settings`.
    static func looked(_ scan: Scan) -> String {
        "\(scan.projects) project\(scan.projects == 1 ? "" : "s"), shell files, app settings"
    }

    /// Each place and what is in it: `shop/.env   Stripe live · Resend`.
    static func rows(_ offers: [Offer]) -> [(place: String, keys: [String])] {
        var order: [Place] = []
        var keys: [Place: [String]] = [:]
        for offer in offers {
            for place in offer.places {
                if keys[place] == nil { order.append(place) }
                keys[place, default: []].append(KeysBoard.field(offer.title))
            }
        }
        func rank(_ place: Place) -> Int {
            switch place { case .project: 0; case .shell: 1; case .app: 2 }
        }
        return order.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map { (shown($0.element), MCPFixText.unique(keys[$0.element] ?? [])) }
    }

    static func lines(_ plan: Plan, scan: Scan, ink: Ink, width: Int) -> [String] {
        let count = plan.offers.count
        var lines = [
            ink.header("keys find", state: count > 0 ? .watching : .on, right: looked(scan), width: width), "",
        ]
        if count > 0 {
            lines += [
                "  \(ink.warn(KeysBoard.triangle)) \(ink.name("\(count) key\(count == 1 ? "" : "s") any agent on this Mac could read"))", "",
            ]
            let rows = rows(plan.offers)
            let column = max(24, (rows.map(\.place.count).max() ?? 0) + 2)
            for row in rows { lines.append("    " + MCPGlance.pad(row.place, column) + ink.detail(row.keys.joined(separator: " · "))) }
        } else {
            lines.append("  \(ink.done) No new keys lying around")
        }
        for sighting in plan.differs {
            lines.append(
                "  " + ink.detail("\(shown(sighting.place)) has another \(KeysBoard.field(KeyBook.service(named: sighting.name).title)) key; rv keeps one per name"))
        }
        if scan.partial { lines.append("  " + ink.detail("rv stopped looking after \(maximumFolders.formatted()) folders.")) }
        return lines
    }

    /// What `--clean` would empty.
    static func leftHint(_ sightings: [Sighting], ink: Ink) -> [String] {
        guard sightings.isEmpty == false else { return [] }
        return ["", "  " + MCPGlance.hint("rv keys find --clean", "take the values out of those files", ink)]
    }
}
