#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVEngine
import RVUndo

/// A copy a lean cut runs only after: `target`, kept in `cwd`.
struct CopyFirst: Sendable, Equatable {
    let cwd: String
    let target: UndoTarget
    /// For a command rv could not read: what it may change
    /// (`UndoRequest.unread`).
    var unread: UnreadWrites? = nil
}

extension LeanStops {
    /// Discards of named files rv can copy first (`git checkout --
    /// Package.resolved`, `git checkout origin/x -- Sources`, `git restore
    /// Package.resolved`): cut only once a whole copy of every unsaved
    /// change they could overwrite is kept. `.`, the repository root,
    /// globs, pathspec magic, `--pathspec-from-file` and `-p` stay stopped,
    /// as do `git reset --hard`, `git clean` and `git stash clear`.
    /// The built-in working-tree discard is on it too, for the spellings no
    /// pack pattern names (`git checkout -q origin/x -- Sources`); a reset,
    /// clean or forced switch has no named paths and keeps its stop.
    static let copyFirstRules: Set<RuleID> = Set(
        ["checkout-discard", "restore-worktree", "checkout-ref-discard"]
            .map { RuleID(pack: .coreGit, pattern: $0) })
        .union([BuiltinRule.workingTreeDiscard.ruleID])

    /// The copy `read` (the verdict for `segment`) needs before it may run,
    /// or nil when it stops: a plain `git checkout`/`git restore` (no git
    /// option before the subcommand, no variable, no chain), every path
    /// named, none of them `.` or above the folder it runs in.
    static func copyFirstTarget(_ read: EvaluationResult, segment: String) -> UndoTarget? {
        guard case .deny(let deny) = read.decision, copyFirstRules.contains(deny.ruleID),
              isPlainWorktreeCommand(segment)
        else { return nil }
        // A redirect to /dev/null can leave the verdict carrying the
        // redirect's write: the git words decide.
        switch read.analysis.gitAction ?? analyzeGit(ShellCommand(rawValue: segment)).gitAction {
        case .discardWorktree(let pathspecs, let source)? where isExplicit(pathspecs):
            return .gitPathspecs(pathspecs, source: source)
        case .restore(let pathspecs, .worktree, let source)? where isExplicit(pathspecs):
            return .gitPathspecs(pathspecs, source: source)
        case .restore(let pathspecs, .worktreeAndIndex, let source)? where isExplicit(pathspecs):
            // `--staged --worktree` with no source takes HEAD's files.
            return .gitPathspecs(pathspecs, source: source ?? "HEAD")
        default:
            return nil
        }
    }

    /// `git checkout …` or `git restore …` itself, with only output
    /// plumbing (`2>/dev/null`, `2>&1`) besides its words: no `git -C`,
    /// `-c`, `--git-dir`, no `GIT_DIR=`, no substitution, no `-p` or
    /// pathspec file, no `--recurse-submodules` or
    /// `--ignore-skip-worktree-bits`.
    static func isPlainWorktreeCommand(_ segment: String) -> Bool {
        var text = segment
        for plumbing in ["&>/dev/null", "2>/dev/null", "1>/dev/null", ">/dev/null", "2>&1", "1>&2", ">&2"] {
            text = text.replacingOccurrences(of: plumbing, with: " ")
        }
        // The segment list cuts `2>&1` at its `&`: a bare `2>` at the end.
        if text.hasSuffix(" 2>") { text.removeLast(2) }
        guard text.contains(where: { ";&|()<>$`{}\\\n'\"".contains($0) }) == false else { return false }
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard words.count >= 3, words[0] == "git", words[1] == "checkout" || words[1] == "restore" else {
            return false
        }
        // Submodules and skip-worktree entries are outside the copy.
        return words.dropFirst(2).contains {
            $0 == "-p" || $0 == "--patch" || $0.hasPrefix("--pathspec") || ($0.hasPrefix("-") && $0.hasPrefix("--") == false && $0.contains("p"))
                || $0.contains("recurse-submodules") || $0.hasPrefix("--ignore-skip-worktree")
        } == false
    }

    /// Every pathspec a plain relative or absolute path: not `.` or a
    /// folder above (`..`, `src/../..`), no glob, `:` magic, `~` or option.
    static func isExplicit(_ pathspecs: [String]) -> Bool {
        guard pathspecs.isEmpty == false else { return false }
        return pathspecs.allSatisfy { spec in
            guard spec.isEmpty == false, spec.hasPrefix(":") == false, spec.hasPrefix("-") == false,
                  spec.hasPrefix("~") == false, spec.contains(where: { "*?[]\\$`".contains($0) }) == false
            else { return false }
            if spec.hasPrefix("/") { return LexicalPath.normalized(spec) != "/" }
            var depth = 0
            for part in spec.split(separator: "/") where part != "." {
                depth += part == ".." ? -1 : 1
                if depth < 0 { return false }
            }
            return depth > 0
        }
    }
}

/// A command's top-level chain as the shell runs it: each simple command
/// with the operator after it, so rv can tell which folder a segment runs
/// in. A segment after `cd /x &&` runs in `/x` only; after `cd /x;` it may
/// run in `/x` or where the command started.
struct ChainPlaces {
    struct Part {
        var text: String
        /// The operator after it: `&&`, `||`, `;`, `|`, `&`, newline, or
        /// empty at the end.
        var next: String
        /// It holds a group, a substitution or a backtick: a `cd` there may
        /// or may not move the shell.
        var grouped: Bool
    }

    let parts: [Part]
    let cwd: WorkingDirectory?
    let home: HomePath?

    init(command: ShellCommand, cwd: WorkingDirectory?, home: HomePath?) {
        self.parts = Self.split(command.rawValue)
        self.cwd = cwd
        self.home = home
    }

    /// The parts `segment` is (exactly, or the start of one when the
    /// segment list cut a `2>&1` short).
    func indices(of segment: String) -> [Int] {
        let exact = parts.indices.filter { parts[$0].text == segment }
        if exact.isEmpty == false { return exact }
        return parts.indices.filter { parts[$0].text.hasPrefix(segment) && segment.isEmpty == false }
    }

    /// Every folder `segment` may run in, or nil when rv cannot list them.
    func folders(before segment: String) -> [String]? {
        let found = indices(of: segment)
        guard found.isEmpty == false else { return nil }
        var all: [String] = []
        for index in found {
            guard let folders = folders(at: index) else { return nil }
            for folder in folders where all.contains(folder) == false { all.append(folder) }
        }
        return all
    }

    /// The folders part `index` may run in: one, when every `cd` before it
    /// is an `&&` link it is reached only through; otherwise every folder
    /// a run of those `cd`s could leave, and then only when each is a
    /// literal absolute one (a failed relative `cd` lands anywhere).
    func folders(at index: Int) -> [String]? {
        let moves = (0..<index).filter { changesDirectory(parts[$0].text) }
        let texts = parts[..<index].map(\.text)
        if moves.allSatisfy({ reachedOnlyThrough($0, to: index) }) {
            guard let folder = directoryAfter(texts, workingDirectory: cwd?.rawValue, home: home?.rawValue)
            else { return nil }
            return [folder]
        }
        guard moves.allSatisfy({ literalAbsoluteMove(parts[$0].text) }),
              parts[..<index].contains(where: \.grouped) == false
        else { return nil }
        var folders: [String] = []
        for end in 0...index {
            guard let folder = directoryAfter(
                Array(texts[..<end]), workingDirectory: cwd?.rawValue, home: home?.rawValue)
            else { return nil }
            if folders.contains(folder) == false { folders.append(folder) }
        }
        return folders
    }

    /// Whether the shell reaches part `target` only once the `cd` at
    /// `move` succeeded: the `cd` starts its list (after `&&`, `;` or a
    /// newline, never `|` or `||`), every link from it to `target` is
    /// `&&` (or a pipe inside a later link), and nothing between groups.
    func reachedOnlyThrough(_ move: Int, to target: Int) -> Bool {
        if move > 0, ["&&", ";", "\n"].contains(parts[move - 1].next) == false { return false }
        guard parts[move].next == "&&" else { return false }
        for index in move..<target {
            if parts[index].grouped { return false }
            if index > move, ["&&", "|"].contains(parts[index].next) == false { return false }
        }
        return true
    }

    /// `cd /abs/path` or `cd ~/path`, nothing more.
    func literalAbsoluteMove(_ text: String) -> Bool {
        let words = text.split(separator: " ").map(String.init)
        guard words.count == 2, words[0] == "cd" else { return false }
        return (words[1].hasPrefix("/") || words[1].hasPrefix("~/"))
            && words[1].contains(where: { "$`*?[{'\"\\".contains($0) }) == false
    }

    /// The command deletes nothing anywhere (every segment read in the
    /// folder the `cd`s before it leave).
    func deletesNothing(_ command: ShellCommand) -> Bool {
        let context = FilesystemAnalysisContext(workingDirectory: cwd, homeDirectory: home)
        return directoryTrackedFilesystemActions(command, context: context).allSatisfy {
            if case .delete = $0 { return false }
            return true
        }
    }

    /// Whether part `text` may move the shell (a directory verb, or a
    /// head the shell expands first).
    static func changesDirectory(_ text: String) -> Bool {
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\t" })
        return words.contains { ["cd", "pushd", "popd"].contains(String($0)) }
            || words.first.map { $0.contains(where: { "$`\\*?[{'\"(".contains($0) }) } ?? false
    }

    private func changesDirectory(_ text: String) -> Bool { Self.changesDirectory(text) }

    /// Splits on `&&`, `||`, `;`, `|`, `&` and newlines outside quotes;
    /// `>&`, `<&`, `&>` and `|&` stay redirects or pipes.
    static func split(_ raw: String) -> [Part] {
        var parts: [Part] = []
        var current = String.UnicodeScalarView()
        var grouped = false
        var inSingle = false
        var inDouble = false
        let scalars = Array(raw.unicodeScalars)
        var index = 0
        func cut(_ next: String) {
            let text = String(current).trimmingCharacters(in: .whitespaces)
            if text.isEmpty == false || next.isEmpty == false {
                parts.append(Part(text: text, next: next, grouped: grouped))
            }
            current = String.UnicodeScalarView()
            grouped = false
        }
        while index < scalars.count {
            let scalar = scalars[index]
            let following: Unicode.Scalar? = index + 1 < scalars.count ? scalars[index + 1] : nil
            let previous: Unicode.Scalar? = index > 0 ? scalars[index - 1] : nil
            if scalar == "'", inDouble == false {
                inSingle.toggle()
            } else if scalar == "\"", inSingle == false {
                inDouble.toggle()
            } else if inSingle == false {
                if scalar == "`" || (scalar == "$" && following == "(") { grouped = true }
                if inDouble == false {
                    if "(){}".unicodeScalars.contains(scalar) { grouped = true }
                    if scalar == ";" || scalar == "\n" {
                        cut(scalar == ";" ? ";" : "\n")
                        index += 1
                        continue
                    }
                    if scalar == "&", previous != ">", previous != "<", following != ">" {
                        if following == "&" { cut("&&"); index += 2 } else { cut("&"); index += 1 }
                        continue
                    }
                    if scalar == "|", previous != ">" {
                        if following == "|" { cut("||"); index += 2 } else {
                            cut("|")
                            index += following == "&" ? 2 : 1
                        }
                        continue
                    }
                }
            }
            current.append(scalar)
            index += 1
        }
        cut("")
        return parts.filter { $0.text.isEmpty == false }
    }
}

/// Temp-folder cleanup after a `cd`: `cd /tmp/x/scratch && rm -rf build`.
/// Every `cd` before the delete is a literal absolute move into a system
/// temp folder (`LeanStops.isBelowTemporaryRoot`), the delete is a plain
/// `rm` of named paths, and in every folder it may run in each target
/// resolves strictly below that folder, as `LeanStops.cleansTemporary`
/// accepts. `cd ~ && rm -rf x`, `cd / && rm -rf …` and `cd /tmp && rm -rf /`
/// stay stopped.
enum TempCleanup {
    struct Proven: Equatable {
        let segment: String
        /// Normalized absolute paths it deletes.
        let targets: [String]
    }

    static func segments(_ chain: ChainPlaces) -> [Proven] {
        var proven: [Proven] = []
        for index in chain.parts.indices {
            let text = chain.parts[index].text
            guard isPlainRemove(text) else { continue }
            let moves = (0..<index).filter { ChainPlaces.changesDirectory(chain.parts[$0].text) }
            guard moves.isEmpty == false,
                  moves.allSatisfy({ movesIntoTemporary(chain.parts[$0].text) }),
                  let folders = chain.folders(at: index), folders.count == 1
            else { continue }
            var targets: [String] = []
            var cleans = true
            for folder in folders {
                guard LeanStops.isBelowTemporaryRoot(LexicalPath.normalized(folder)),
                      let here = WorkingDirectory(validating: folder)
                else { cleans = false; break }
                let context = FilesystemAnalysisContext(workingDirectory: here, homeDirectory: chain.home)
                let actions = directoryTrackedFilesystemActions(ShellCommand(rawValue: text), context: context)
                guard actions.isEmpty == false else { cleans = false; break }
                for action in actions {
                    guard case .delete = action, LeanStops.cleansTemporary(action, cwd: chain.cwd, base: folder),
                          LeanStops.cleansTemporary(action, cwd: here, base: folder),
                          action.targets.allSatisfy({
                              isStrictlyBelow($0, folder: folder) && staysBelowOnDisk($0, folder: folder)
                          })
                    else { cleans = false; break }
                    targets += action.targets.map { LexicalPath.normalized($0.canonical) }
                }
                if cleans == false { break }
            }
            if cleans { proven.append(Proven(segment: text, targets: targets)) }
        }
        return proven
    }

    /// `rm` with only `-r`/`-f`/`-R` flags and literal operands.
    static func isPlainRemove(_ text: String) -> Bool {
        guard let words = literalWords(text), words.first == "rm", words.count >= 2 else { return false }
        var operands = 0
        for word in words.dropFirst() {
            if word.hasPrefix("-") {
                guard word.count > 1, word.dropFirst().allSatisfy({ "rRf".contains($0) })
                    || ["--recursive", "--force"].contains(word)
                else { return false }
            } else {
                operands += 1
            }
        }
        return operands > 0
    }

    /// `cd /tmp/x` with a literal absolute folder below a temp root.
    static func movesIntoTemporary(_ text: String) -> Bool {
        guard let words = literalWords(text), words.count == 2, words[0] == "cd", words[1].hasPrefix("/")
        else { return false }
        return LeanStops.isBelowTemporaryRoot(LexicalPath.normalized(words[1]))
    }

    /// The words of `text` as the shell passes them, when each is plain
    /// text: a word may sit whole inside one pair of quotes (`"/tmp/x/sub"`,
    /// the spelling a resolved `"$d/sub"` leaves), and nothing in any word
    /// expands, globs, redirects or ends the command. Nil otherwise.
    static func literalWords(_ text: String) -> [String]? {
        var words: [String] = []
        for word in text.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            var inner = word
            if let quote = inner.first, quote == "\"" || quote == "'" {
                guard inner.count >= 2, inner.last == quote else { return nil }
                inner = inner.dropFirst().dropLast()
            }
            guard inner.isEmpty == false,
                  inner.contains(where: { "$`*?[]{}~<>|;&()'\"\\\n".contains($0) }) == false
            else { return nil }
            words.append(String(inner))
        }
        return words
    }

    /// The target read on disk, not only as written: walked from `/` as
    /// spelled (the folder, then the target), every part that exists is a
    /// real folder or file, no symlink but macOS's own `/tmp` and `/var`
    /// (`/tmp/x/home` → `~` makes `rm -rf home/Documents` a delete in the
    /// home folder, and `home/../x` one beside it). A `..` steps back only
    /// over parts proven real. A part rv cannot read stops it.
    static func staysBelowOnDisk(_ target: FilesystemTarget, folder: String) -> Bool {
        let spelled = target.apparent.hasPrefix("/") ? target.apparent : folder + "/" + target.apparent
        var parts: [Substring] = []
        var missing = false
        for part in spelled.split(separator: "/") where part != "." {
            if part == ".." {
                guard parts.isEmpty == false, missing == false else { return false }
                parts.removeLast()
                continue
            }
            parts.append(part)
            if missing { continue }
            let path = "/" + parts.joined(separator: "/")
            var info = stat()
            // unsafe: lstat gets String arguments as C strings that live for the call; `&` passes pointers to
            // locals (`info`) that outlive the call.
            if unsafe lstat(path, &info) != 0 {
                guard errno == ENOENT else { return false }
                missing = true
                continue
            }
            if (info.st_mode & S_IFMT) == S_IFLNK, ["/tmp", "/var"].contains(path) == false { return false }
        }
        return LeanStops.isBelowTemporaryRoot("/" + parts.joined(separator: "/"))
    }

    private static func isStrictlyBelow(_ target: FilesystemTarget, folder: String) -> Bool {
        let path = LexicalPath.normalized(target.canonical)
        let base = LexicalPath.normalized(folder)
        return [base, "/private" + base].contains { path.hasPrefix($0 + "/") && path.count > $0.count + 1 }
    }
}
