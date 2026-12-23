/// A git config file, read to tell which of its settings can run a program
/// (``BoxRunOnMac``). Pure: the text in, its settings out.
///
/// It reads what git's own parser reads: a key on its section's line,
/// `[section "name"]` and `[section.name]`, quotes, escapes, comments and a
/// value carried over a line by `\`. Text git would refuse is nil.
enum BoxGitConfig {
    struct Setting: Hashable, Sendable {
        /// Lower-cased, as git compares them.
        var section: String
        /// The quoted name, as written; nil without one.
        var name: String?
        var key: String
        /// Nil for a key alone (`bare`), which git reads as true.
        var value: String?
    }

    static func settings(_ text: String) -> [Setting]? {
        // By scalar: Swift reads "\r\n" as one Character.
        let text = Array(text.unicodeScalars)
        var at = 0
        var found: [Setting] = []
        var section: (name: String, sub: String?)?
        func isLetter(_ scalar: Unicode.Scalar) -> Bool { ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) }
        func isWord(_ scalar: Unicode.Scalar) -> Bool { isLetter(scalar) || ("0"..."9").contains(scalar) || scalar == "-" }
        while at < text.count {
            let scalar = text[at]
            if [" ", "\t", "\r", "\n"].contains(scalar) {
                at += 1
            } else if scalar == "#" || scalar == ";" {
                while at < text.count, text[at] != "\n" { at += 1 }
            } else if scalar == "[" {
                at += 1
                guard let header = header(text, &at, isWord) else { return nil }
                section = header
            } else if isLetter(scalar), let section {
                var key = String.UnicodeScalarView()
                while at < text.count, isWord(text[at]) {
                    key.append(text[at])
                    at += 1
                }
                while at < text.count, text[at] == " " || text[at] == "\t" || text[at] == "\r" { at += 1 }
                var setting = Setting(section: section.name, name: section.sub, key: String(key).lowercased())
                if at < text.count, text[at] == "=" {
                    at += 1
                    guard let value = value(text, &at) else { return nil }
                    setting.value = value
                } else if at < text.count, text[at] != "\n" {
                    return nil
                }
                found.append(setting)
            } else {
                return nil
            }
        }
        return found
    }

    /// The rest of `[section]`, `[section.name]` or `[section "name"]`.
    private static func header(
        _ text: [Unicode.Scalar], _ at: inout Int, _ isWord: (Unicode.Scalar) -> Bool
    ) -> (name: String, sub: String?)? {
        var name = String.UnicodeScalarView()
        while at < text.count, isWord(text[at]) || text[at] == "." {
            name.append(text[at])
            at += 1
        }
        guard name.isEmpty == false else { return nil }
        let lower = String(name).lowercased()
        var quoted: String?
        while at < text.count, text[at] == " " || text[at] == "\t" { at += 1 }
        if at < text.count, text[at] == "\"" {
            at += 1
            var sub = String.UnicodeScalarView()
            while at < text.count, text[at] != "\"" {
                if text[at] == "\\" { at += 1 }
                guard at < text.count, text[at] != "\n" else { return nil }
                sub.append(text[at])
                at += 1
            }
            at += 1
            quoted = String(sub)
        }
        guard at < text.count, text[at] == "]" else { return nil }
        at += 1
        guard let dot = lower.firstIndex(of: ".") else { return (lower, quoted) }
        let rest = String(lower[lower.index(after: dot)...])
        return (String(lower[..<dot]), quoted.map { rest + "." + $0 } ?? rest)
    }

    /// The value after `=`, up to the end of its line.
    private static func value(_ text: [Unicode.Scalar], _ at: inout Int) -> String? {
        var value = String.UnicodeScalarView()
        var blanks = String.UnicodeScalarView()
        var inQuotes = false
        while at < text.count, text[at] != "\n" {
            let scalar = text[at]
            at += 1
            if inQuotes == false, [" ", "\t", "\r"].contains(scalar) {
                // Inside the value they count; before and after it they don't.
                if value.isEmpty == false { blanks.append(scalar) }
                continue
            }
            if inQuotes == false, scalar == "#" || scalar == ";" {
                while at < text.count, text[at] != "\n" { at += 1 }
                break
            }
            if scalar == "\"" {
                inQuotes.toggle()
                continue
            }
            value.append(contentsOf: blanks)
            blanks = String.UnicodeScalarView()
            guard scalar == "\\" else {
                value.append(scalar)
                continue
            }
            if at < text.count, text[at] == "\r" { at += 1 }
            guard at < text.count else { return nil }
            switch text[at] {
            case "\n": break
            case "t": value.append("\t")
            case "n": value.append("\n")
            case "b": value.append("\u{8}")
            case "\\", "\"": value.append(text[at])
            default: return nil
            }
            at += 1
        }
        return inQuotes ? nil : String(value)
    }

    // MARK: What can't run a program

    /// The settings git, clones, branches and forge tools write as they
    /// work, none of which runs a program or reads another config file.
    /// Everything else might, so it is held: git keeps adding such keys.
    static func isPlain(_ setting: Setting) -> Bool {
        // `ext::sh -c …` and `helper::address` start a program.
        guard setting.value?.contains("::") != true else { return false }
        let named: Bool
        let keys: Set<String>
        switch setting.section {
        case "advice", "status": return setting.name == nil
        case "color": return true
        case "core":
            named = false
            keys = [
                "bare", "repositoryformatversion", "filemode", "logallrefupdates", "ignorecase", "precomposeunicode",
                "symlinks", "autocrlf", "eol", "safecrlf", "abbrev", "quotepath", "sparsecheckout",
                "sparsecheckoutcone", "whitespace", "longpaths",
            ]
        case "extensions":
            named = false
            keys = ["objectformat", "refstorage", "worktreeconfig"]
        case "user":
            named = false
            keys = ["name", "email", "useconfigonly"]
        case "branch":
            named = true
            keys = [
                "remote", "merge", "rebase", "pushremote", "description", "vscode-merge-base",
                "github-pr-owner-number", "gh-merge-base",
            ]
        case "remote":
            named = true
            keys = ["url", "pushurl", "fetch", "push", "tagopt", "prune", "mirror", "gh-resolved"]
        case "submodule":
            named = true
            keys = ["url", "active", "branch", "ignore"]
        case "pull", "fetch", "push", "merge", "rebase", "init", "rerere", "diff", "commit", "log", "tag":
            named = false
            keys = [
                "rebase", "ff", "prune", "prunetags", "default", "autosetupremote", "followtags", "conflictstyle",
                "autosquash", "autostash", "updaterefs", "defaultbranch", "enabled", "algorithm", "renames",
                "colormoved", "noprefix", "mnemonicprefix", "verbose", "date", "decorate", "sort",
            ]
        default: return false
        }
        return keys.contains(setting.key) && (named || setting.name == nil)
    }

    /// Whether `text` sets something that might run a program and that
    /// `before` (the Mac's own version) does not set the same way already.
    static func addsRisk(_ text: String, before: String?) -> Bool {
        guard let after = settings(text) else { return true }
        let had = Set(before.flatMap(settings) ?? [])
        return after.contains { had.contains($0) == false && isPlain($0) == false }
    }

    /// Paths the settings of the project's `.git/config` run or read, as
    /// written (a hooks folder, a filter's script, an included file):
    /// an included file is relative to the config's own folder, the rest to
    /// the project. A word
    /// of a command counts only with a `/` in it: git looks a bare name up
    /// in PATH, and `!make test` says nothing about the folder `test`.
    static func runs(_ text: String) -> [(path: String, isInclude: Bool)] {
        (settings(text) ?? []).filter { isPlain($0) == false }.flatMap { setting -> [(path: String, isInclude: Bool)] in
            guard let value = setting.value else { return [] }
            if setting.section.hasPrefix("include") { return [(value, true)] }
            if setting.section == "core", setting.key == "hookspath" { return [(value, false)] }
            return value.split { " \t\"'!;|&()=".contains($0) }.map(String.init).filter { $0.contains("/") }
                .map { ($0, false) }
        }
    }
}
