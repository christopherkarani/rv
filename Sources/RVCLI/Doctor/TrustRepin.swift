import Foundation
import RVDomain
import RVPresentation

/// One installed binary's signature, as the re-pin rule reads it. The
/// live probe (`TrustRepinProbe`, macOS) fills it from the Security
/// framework; tests build it by hand.
struct RepinSigner: Equatable, Sendable {
    enum Signature: Equatable, Sendable {
        case missing
        case unsigned
        /// Signed, but the signature does not verify.
        case invalid
        case adHoc
        /// Signed by a team, but not with a Developer ID Application certificate.
        case notDeveloperID(identifier: String, team: String)
        case developerID(identifier: String, team: String, teamName: String?)
    }

    /// Manifest role: `service`, `workspaceHost` or `cli`.
    var role: String
    var path: String
    var signature: Signature
    var hardenedRuntime: Bool = true
    var injectionFree: Bool = true

    /// `rvd`, `the box helper`, `rv`.
    var name: String { TrustRepinRule.componentName(role) }
}

/// One entry of the installed manifest, its string fields kept as they
/// are so an entry rv does not re-pin is written back unchanged.
struct RepinEntry: Equatable, Sendable {
    var fields: [String: String]

    var role: String { fields["role"] ?? "" }
    var developmentCDHash: String? { fields["developmentCDHash"] }
    var developmentPath: String? { fields["developmentExecutablePath"] }
    /// The team of a production (Developer ID) entry.
    var team: String? { developmentCDHash == nil ? fields["requiredTeamIdentifier"] : nil }
}

/// Why doctor offers no automatic re-pin. Each says why in words, and
/// the person gets the signing-script line instead.
enum RepinRefusal: Equatable, Sendable {
    case manifestUnreadable
    case rvdMissing
    case unsigned(String)
    case invalid(String)
    case adHoc(String)
    case notDeveloperID(String, team: String)
    case notHardened(String)
    case injectable(String)
    case unsafeIdentity(String)
    case teamsDiffer([String])
    case manifestNamesTwoTeams([String])
    case otherTeam(build: String, manifest: String)
    case devPinOtherSigner(String)
    case noTeamToMatch
    /// The binary at a role's path is not that component (security review
    /// M1): another team-signed rv binary copied over it must never be pinned.
    case wrongComponent(String, found: String)

    var words: String {
        switch self {
        case .manifestUnreadable: "rv could not read the trust file's entries"
        case .rvdMissing: "rvd is not installed"
        case .unsigned(let name): "\(name) is not signed"
        case .invalid(let name): "\(name)'s signature does not verify"
        case .adHoc(let name): "\(name) is a development build (ad-hoc signed)"
        case .notDeveloperID(let name, let team): "\(name) is signed by team \(team), but not with Developer ID"
        case .notHardened(let name): "\(name) is signed without hardened runtime"
        case .injectable(let name): "\(name) is signed with entitlements that allow code injection"
        case .unsafeIdentity(let name): "\(name)'s signing identifier or team has characters a pin can't hold"
        case .teamsDiffer(let teams): "rv's files are signed by different teams (\(teams.joined(separator: ", ")))"
        case .manifestNamesTwoTeams(let teams): "the trust file names more than one team (\(teams.joined(separator: ", ")))"
        case .otherTeam(let build, let manifest): "this rv is signed by team \(build), and this Mac trusts team \(manifest)"
        case .devPinOtherSigner(let role): "this Mac pins a development \(TrustRepinRule.componentName(role)); rv won't widen that to every build from a team"
        case .noTeamToMatch: "the trust file names no team this rv could match"
        case .wrongComponent(let name, let found): "the file installed as \(name) is signed as \(found), not as \(name)"
        }
    }
}

enum RepinDecision: Equatable, Sendable {
    /// Every pinned binary is already trusted.
    case notNeeded
    case refuse(RepinRefusal)
    case offer(DoctorRepin)
}

/// The same-team re-pin rule (guardrail 6: never pin a build from another
/// signer). Pure. An offer needs every one of rv's binaries (rvd, and the
/// box helper and rv-cli when installed) to carry a valid, hardened
/// Developer ID signature with no injection entitlement, all from one
/// team, and the manifest to already name that team: in a production
/// entry, or, when it has none, through a pinned development build that
/// is itself signed by that team. Anything else is a refusal.
enum TrustRepinRule {
    /// The roles a re-pin may write, in manifest order.
    static let roles = ["service", "workspaceHost", "cli"]

    /// The one signing identifier each role's binary may carry
    /// (`Scripts/sign-macos.sh`: `dev.rv.<name>`). A re-pin binds a role to
    /// exactly this, never to whatever file sits at the user-writable path.
    static let identifiers = [
        "service": "dev.rv.rvd", "workspaceHost": "dev.rv.rv-workspace-host", "cli": "dev.rv.rv-cli",
    ]

    static func componentName(_ role: String) -> String {
        switch role {
        case "service": "rvd"
        case "workspaceHost": "the box helper"
        case "cli": "rv"
        default: role
        }
    }

    /// - Parameters:
    ///   - entries: the installed manifest's entries; nil when they could
    ///     not be read as plain string fields.
    ///   - signers: this rv's installed binaries for `roles`.
    ///   - untrusted: the roles whose installed binary the manifest does
    ///     not trust now (a failing entry, or no entry).
    ///   - devSigners: the signature of each pinned development build, by
    ///     its pinned path.
    ///   - manifestSHA256: the bytes doctor read, so the root step can
    ///     refuse a manifest that changed since.
    static func decide(
        entries: [RepinEntry]?, signers: [RepinSigner], untrusted: Set<String>,
        devSigners: [String: RepinSigner.Signature], manifestSHA256: String
    ) -> RepinDecision {
        let present = signers.filter { roles.contains($0.role) && $0.signature != .missing }
        let needed = Set(present.map(\.role)).intersection(untrusted)
        guard needed.isEmpty == false else { return .notNeeded }
        guard let entries else { return .refuse(.manifestUnreadable) }
        guard present.contains(where: { $0.role == "service" }) else { return .refuse(.rvdMissing) }

        // Every binary: a valid, hardened Developer ID signature.
        var team: String?
        var teamName: String?
        var teams: [String] = []
        for signer in present {
            switch signer.signature {
            case .missing: continue
            case .unsigned: return .refuse(.unsigned(signer.name))
            case .invalid: return .refuse(.invalid(signer.name))
            case .adHoc: return .refuse(.adHoc(signer.name))
            case .notDeveloperID(_, let other): return .refuse(.notDeveloperID(signer.name, team: other))
            case .developerID(let identifier, let signed, let name):
                guard signer.hardenedRuntime else { return .refuse(.notHardened(signer.name)) }
                guard signer.injectionFree else { return .refuse(.injectable(signer.name)) }
                guard safeIdentifier(identifier), safeTeam(signed) else { return .refuse(.unsafeIdentity(signer.name)) }
                guard identifier == identifiers[signer.role] else {
                    return .refuse(.wrongComponent(signer.name, found: identifier))
                }
                if teams.contains(signed) == false { teams.append(signed) }
                team = team ?? signed
                teamName = teamName ?? name
            }
        }
        guard teams.count == 1, let team else { return .refuse(.teamsDiffer(teams.sorted())) }

        // The manifest must already name that team.
        let named = Array(Set(entries.compactMap(\.team))).sorted()
        if named.count > 1 { return .refuse(.manifestNamesTwoTeams(named)) }
        if let manifestTeam = named.first {
            guard manifestTeam == team else { return .refuse(.otherTeam(build: team, manifest: manifestTeam)) }
        }
        // Only a production (team) pin is ever re-pinned (security review
        // S1): replacing a development cdhash pin with a team pin would trust
        // every build with that identifier, and breaks the dev-trust
        // script's uninstall receipt. Those get the signing line.
        if let dev = entries.first(where: { needed.contains($0.role) && $0.developmentCDHash != nil }) {
            return .refuse(.devPinOtherSigner(dev.role))
        }
        guard named.isEmpty == false else { return .refuse(.noTeamToMatch) }
        // An existing entry must already name the same component.
        for entry in entries where needed.contains(entry.role) {
            if let pinned = entry.fields["requiredIdentifier"], pinned != identifiers[entry.role] {
                return .refuse(.wrongComponent(componentName(entry.role), found: pinned))
            }
        }

        let pinned = present.filter { needed.contains($0.role) }.sorted {
            (roles.firstIndex(of: $0.role) ?? 0) < (roles.firstIndex(of: $1.role) ?? 0)
        }
        let binaries = pinned.compactMap { signer -> DoctorPinnedBinary? in
            guard case .developerID(let identifier, _, _) = signer.signature else { return nil }
            return DoctorPinnedBinary(role: signer.role, path: signer.path, identifier: identifier)
        }
        var written: [RepinEntry] = []
        for entry in entries {
            if let binary = binaries.first(where: { $0.role == entry.role }) {
                written.append(production(binary, team: team))
            } else {
                written.append(entry)
            }
        }
        for binary in binaries where entries.contains(where: { $0.role == binary.role }) == false {
            written.append(production(binary, team: team))
        }
        return .offer(DoctorRepin(
            team: team, teamName: teamName, binaries: binaries, manifest: RepinManifest.render(written),
            previousSHA256: manifestSHA256))
    }

    /// The Developer ID requirement the manifest pins and the root step
    /// checks each binary against: Apple's anchor, the Developer ID
    /// intermediate, a Developer ID Application leaf, the identifier and
    /// the team (the rule install.sh applies).
    static func requirement(identifier: String, team: String) -> String {
        "anchor apple generic and identifier \"\(identifier)\" and "
            + "certificate 1[field.1.2.840.113635.100.6.2.6] exists and "
            + "certificate leaf[field.1.2.840.113635.100.6.1.13] exists and "
            + "certificate leaf[subject.OU] = \"\(team)\""
    }

    static func production(_ binary: DoctorPinnedBinary, team: String) -> RepinEntry {
        RepinEntry(fields: [
            "role": binary.role,
            "requirement": requirement(identifier: binary.identifier, team: team),
            "requiredIdentifier": binary.identifier,
            "requiredTeamIdentifier": team,
        ])
    }

    /// The manifest loader's charset (`ProtectedPeerTrustConfiguration.parse`).
    static func safeIdentifier(_ text: String) -> Bool {
        text.isEmpty == false && text.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0))
        }
    }

    static func safeTeam(_ text: String) -> Bool {
        text.isEmpty == false && text.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
    }

    /// The signing-script line printed when doctor won't re-pin.
    static func signingLine(paths: OwnedPaths) -> String {
        "sign the build (RV_RELEASE_SIGN=1 Scripts/release.sh) and reinstall it; for a development build, "
            + "as an administrator: Scripts/phase2a-development-trust.sh install --host "
            + ShellWord.quote(paths.localWorkspaceHost) + " --service " + ShellWord.quote(paths.localRvd)
            + " --cli " + ShellWord.quote(paths.localRvCli)
    }
}

/// The manifest's JSON, read and written as the hooks' parsers take it:
/// an array of objects whose values are all strings (the C parser reads
/// nothing else), compact like `phase2a-development-trust.sh` writes.
enum RepinManifest {
    /// Nil when any entry is not an object of strings.
    static func parse(_ data: Data) -> [RepinEntry]? {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        var entries: [RepinEntry] = []
        for item in array {
            guard let object = item as? [String: Any] else { return nil }
            var fields: [String: String] = [:]
            for (key, value) in object {
                guard let text = value as? String else { return nil }
                fields[key] = text
            }
            guard fields["role"] != nil else { return nil }
            entries.append(RepinEntry(fields: fields))
        }
        return entries
    }

    /// `[{"role":…,…},…]` and a newline: `role` first, then the other
    /// keys in a fixed order.
    static func render(_ entries: [RepinEntry]) -> String {
        let order = ["role", "requirement", "requiredIdentifier", "requiredTeamIdentifier",
                     "developmentCDHash", "developmentExecutablePath"]
        let objects = entries.map { entry -> String in
            let keys = order.filter { entry.fields[$0] != nil }
                + entry.fields.keys.filter { order.contains($0) == false }.sorted()
            return "{" + keys.map { "\(string($0)):\(string(entry.fields[$0] ?? ""))" }.joined(separator: ",") + "}"
        }
        return "[" + objects.joined(separator: ",") + "]\n"
    }

    /// A JSON string literal: `"` and `\` escaped, control characters as `\u00XX`.
    static func string(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case _ where scalar.value < 0x20:
                out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}
