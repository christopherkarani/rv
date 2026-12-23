#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import enum RVDomain.PathText

/// One skill folder in an agent's skills folder on the Mac: its name and
/// its files, relative to the skill folder. A skill may be a link to a
/// folder elsewhere in the home (`npx skills add` links
/// `~/.claude/skills/x` to `~/.agents/skills/x`), and is read where it
/// points.
public struct BoxSkillFolder: Sendable, Equatable {
    public let name: String
    public let files: [String]
    public let bytes: Int
    /// More files than ``BoxSkillStaging/maximumSkillFiles``: `files` stops there.
    public let tooMany: Bool
    /// The real folder the files are read from ("" when unknown).
    public let folder: String
    /// Where `SKILL.md` really is, when it is a link (gstack's skills link
    /// theirs into the gstack skill); nil when it is a file or missing.
    public let linkedSkillFile: String?

    public init(
        name: String, files: [String], bytes: Int, tooMany: Bool = false, folder: String = "",
        linkedSkillFile: String? = nil
    ) {
        self.name = name
        self.files = files
        self.bytes = bytes
        self.tooMany = tooMany
        self.folder = folder
        self.linkedSkillFile = linkedSkillFile
    }

    /// A skill an agent would load: it has a `SKILL.md`, as a file or a link.
    var isSkill: Bool { files.contains(BoxSkillStaging.skillFile) || linkedSkillFile != nil }

    var isTooLarge: Bool {
        tooMany || files.count > BoxSkillStaging.maximumSkillFiles || bytes > BoxSkillStaging.maximumSkillBytes
    }
}

/// Skills come into the box one skill at a time (20 Dec 2026: Chris's
/// `~/.claude/skills` holds 338 skills, 175 of them links, and one 13,902
/// file skill; the whole folder was left out as "more than 512 files" and
/// no skill reached the box). Each skill fits a limit of its own, so one
/// huge skill stays on the Mac alone; all skills together fit a larger
/// one. A git checkout's `.git` and `node_modules` are not skill content
/// and never come along.
public enum BoxSkillStaging {
    /// 512: cloudflare-deploy (about 300 files, 1 MB) is an ordinary skill.
    static let maximumSkillFiles = 512
    static let maximumSkillBytes = 8 << 20
    static let maximumAllSkillFiles = 4_096
    /// Folders inside a skill that are never part of it.
    static let skippedFolders: Set<String> = [".git", "node_modules", "__pycache__", ".venv"]

    static let skillFile = "SKILL.md"

    /// A skill left on the Mac, and how many skills stay with it because
    /// their `SKILL.md` is a link into it.
    public struct Kept: Sendable, Equatable {
        public let name: String
        public let users: Int

        public init(name: String, users: Int) {
            self.name = name
            self.users = users
        }
    }

    /// Which skills stay on the Mac: those too large, and those whose
    /// `SKILL.md` links into one of them (in the box they would load with
    /// their files missing: gstack's 57). A folder with no `SKILL.md` is not
    /// a skill (agents read only `<skills>/<name>/SKILL.md`) and is skipped
    /// without a word. Returns the large ones with their users, and every
    /// name that stays.
    static func kept(_ skills: [BoxSkillFolder]) -> (kept: [Kept], names: Set<String>) {
        let large = skills.filter { $0.isSkill && $0.isTooLarge }
        var users: [String: Int] = [:]
        var names = Set(large.map(\.name))
        for skill in skills where skill.isSkill && skill.isTooLarge == false {
            guard let target = skill.linkedSkillFile,
                let owner = large.first(where: { $0.folder.isEmpty == false && target.hasPrefix($0.folder + "/") })
            else { continue }
            users[owner.name, default: 0] += 1
            names.insert(skill.name)
        }
        return (large.map { Kept(name: $0.name, users: users[$0.name] ?? 0) }, names)
    }

    /// Stages `root`'s skills through `stage` (which applies the per-file,
    /// total, credential and secret rules); returns what stayed out.
    static func stage(root: String, source: BoxHomeSource, stage: (String, Data) -> Void) -> [BoxHomeLeftOut] {
        var leftOut: [BoxHomeLeftOut] = []
        var taken = 0
        let skills = source.listSkills(root)
        let staying = kept(skills).names
        for skill in skills where skill.isSkill {
            let path = "\(root)/\(skill.name)"
            if skill.isTooLarge {
                let size = skill.tooMany ? "over \(maximumSkillFiles) files" : "\(skill.files.count) files, \(skill.bytes >> 20) MB"
                leftOut.append(BoxHomeLeftOut(path: path, reason: "skill too large for a box (\(size))"))
                continue
            }
            if staying.contains(skill.name) {
                leftOut.append(BoxHomeLeftOut(path: path, reason: "its SKILL.md belongs to a skill too large for a box"))
                continue
            }
            guard taken + skill.files.count <= maximumAllSkillFiles else {
                leftOut.append(BoxHomeLeftOut(path: path, reason: "past the \(maximumAllSkillFiles) files all skills may bring"))
                continue
            }
            taken += skill.files.count
            for file in skill.files {
                guard let data = source.readSkillFile(root, skill.name, file) else {
                    leftOut.append(BoxHomeLeftOut(path: "\(path)/\(file)", reason: "over 1 MB or unreadable"))
                    continue
                }
                stage("\(path)/\(file)", data)
            }
        }
        return leftOut
    }

    /// The skills folder `agent` brings into its box, if any.
    public static func root(_ agent: BoxAgentLogin) -> String? {
        BoxHomeStaging.items(agent).lazy.compactMap { item -> String? in
            if case .skills(let root) = item { return root }
            return nil
        }.first
    }

    /// `agent`'s skills that stay on the Mac, from a listing only (no file
    /// is read).
    public static func tooLarge(_ agent: BoxAgentLogin, hostHome: String) -> [Kept] {
        guard let root = root(agent) else { return [] }
        return kept(listSkills(hostHome: hostHome, root: root)).kept
    }

    // MARK: Live I/O

    /// The folder a skill's files are read from: the skill folder itself,
    /// or, for a link, the real folder it points to, which must be inside
    /// the home, not the home itself, and not a place rv never copies from.
    /// Nil for anything else.
    static func skillFolder(hostHome: String, root: String, name: String) -> String? {
        guard BoxHomeStaging.safeRelative(root), BoxHomeStaging.safeRelative(name), name.contains("/") == false,
            name.hasPrefix(".") == false, realFolders(hostHome: hostHome, relative: root)
        else { return nil }
        let entry = "\(hostHome)/\(root)/\(name)"
        var info = stat()
        guard lstat(entry, &info) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            return entry
        case S_IFLNK:
            guard let home = realPath(hostHome), let target = realPath(entry), target.hasPrefix(home + "/"),
                stat(target, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR
            else { return nil }
            let relative = String(target.dropFirst(home.count + 1))
            guard BoxHomeStaging.isNever(relative) == false,
                BoxHomeStaging.neverPrefixes.contains(where: { $0.hasPrefix(relative + "/") }) == false
            else { return nil }
            return target
        default:
            return nil
        }
    }

    /// `relative` and each folder above it, up to the home, are real
    /// folders: a linked `.claude` would pull skills from anywhere.
    static func realFolders(hostHome: String, relative: String) -> Bool {
        var path = relative
        while path.isEmpty == false {
            var info = stat()
            guard lstat("\(hostHome)/\(path)", &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return false }
            path = PathText.deletingLastComponent(path)
        }
        return true
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func listSkills(hostHome: String, root: String) -> [BoxSkillFolder] {
        guard BoxHomeStaging.safeRelative(root), realFolders(hostHome: hostHome, relative: root),
            let names = try? FileManager.default.contentsOfDirectory(atPath: "\(hostHome)/\(root)")
        else { return [] }
        return names.sorted().compactMap { name in
            guard let folder = skillFolder(hostHome: hostHome, root: root, name: name) else { return nil }
            let listed = list(folder: folder, name: name)
            // `folder` is compared with resolved link targets in `kept`, so
            // it is resolved too: a home under a link (`/var` → `/private/var`)
            // must still match.
            let real = realPath(folder) ?? folder
            var info = stat()
            let target = lstat("\(folder)/\(skillFile)", &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
                ? realPath("\(folder)/\(skillFile)") : nil
            return BoxSkillFolder(
                name: listed.name, files: listed.files, bytes: listed.bytes, tooMany: listed.tooMany,
                folder: real, linkedSkillFile: target)
        }
    }

    /// Regular files under `folder`, links inside it never followed.
    static func list(folder: String, name: String) -> BoxSkillFolder {
        var files: [String] = []
        var bytes = 0
        var pending = [""]
        while let sub = pending.popLast() {
            let path = sub.isEmpty ? folder : "\(folder)/\(sub)"
            guard let children = try? FileManager.default.contentsOfDirectory(atPath: path) else { continue }
            for child in children.sorted() {
                let relative = sub.isEmpty ? child : "\(sub)/\(child)"
                var info = stat()
                guard lstat("\(folder)/\(relative)", &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    if skippedFolders.contains(child) == false { pending.append(relative) }
                case S_IFREG:
                    files.append(relative)
                    bytes += Int(info.st_size)
                    if files.count > maximumSkillFiles {
                        return BoxSkillFolder(name: name, files: files, bytes: bytes, tooMany: true, folder: folder)
                    }
                default:
                    continue
                }
            }
        }
        return BoxSkillFolder(name: name, files: files.sorted(), bytes: bytes, folder: folder)
    }

    static func readSkillFile(hostHome: String, root: String, name: String, file: String) -> Data? {
        guard BoxHomeStaging.safeRelative(file),
            file.split(separator: "/").contains(where: { skippedFolders.contains(String($0)) }) == false,
            let folder = skillFolder(hostHome: hostHome, root: root, name: name)
        else { return nil }
        return BoxHomeStaging.readRegularFile("\(folder)/\(file)", relative: file)
    }
}
