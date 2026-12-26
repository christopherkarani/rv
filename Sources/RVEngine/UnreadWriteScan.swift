import Foundation
import RVDomain

/// Reads where a program rv cannot read whole writes. A write counts as
/// known only when its text names the file: a literal, or a name every
/// binding of which is a literal, a list of literals or one literal glob.
/// Anything else that writes, starts a program or loads code rv does not
/// know reads as `anywhere`, so a miss here costs a copy or a stop.
public struct UnreadWriteScan {
    /// What `text` may change in the project, for the copy kept before a
    /// program rv cannot read runs. Read for the copy only: on the host's
    /// lean route what rv cannot read runs (`HostStopList`), so nothing
    /// here stops a command.
    public static func writes(in text: String, project: UnreadProject?) -> UnreadWrites {
        UnreadWriteScan(text, project: project).writes
    }


    let writes: UnreadWrites
    /// A write that names a file the project's copy does not hold: outside
    /// the repository and the temp folders, or inside its `.git`.
    let writesOutside: Bool
    /// It may write anywhere, and its text names a folder outside the
    /// project (`/Users/me/Documents`, `..`, `~/notes`).
    let mayReachOutside: Bool

    init(_ command: String, project: UnreadProject?) {
        var scan = Reader(text: command.replacingOccurrences(of: "\\\"", with: "\""), project: project)
        scan.takeOutKnownWrites()
        scan.takeOutReads()
        let isOpen = scan.isBroken || scan.mayWriteElsewhere
        writesOutside = scan.outside
        mayReachOutside = isOpen && scan.namesOutside
        if isOpen {
            writes = .anywhere(named: UnreadWrites.rebuilt.filter { command.contains($0) }.sorted())
        } else {
            writes = scan.targets.isEmpty ? .nothing : .paths(scan.targets.sorted())
        }
    }

    /// Where a path a program names lands.
    enum Landing: Equatable {
        /// From the repository's root.
        case inside(String)
        case temporary
        case outside
    }

    /// `path` as the program would open it, read without the disk.
    static func landing(_ path: String, project: UnreadProject?) -> Landing {
        guard path.isEmpty == false, path.hasPrefix("~") == false,
              path.contains(where: { "$`{\\".contains($0) }) == false
        else { return .outside }
        let isAbsolute = path.hasPrefix("/")
        var parts = isAbsolute ? [] : (project?.folder ?? []).map { $0[...] }
        for part in path.split(separator: "/") where part != "." {
            guard part == ".." else { parts.append(part); continue }
            guard isAbsolute || parts.isEmpty == false else { return .outside }
            if parts.isEmpty == false { parts.removeLast() }
        }
        if isAbsolute {
            let plain = "/" + parts.joined(separator: "/") + "/"
            if let root = project?.roots.first(where: { plain.hasPrefix($0 + "/") }) {
                parts = Array(parts.dropFirst(root.split(separator: "/").count))
            } else {
                return temporary.contains(where: plain.hasPrefix) ? .temporary : .outside
            }
        }
        guard parts.contains(where: { $0.lowercased() == ".git" }) == false else { return .outside }
        return .inside(parts.joined(separator: "/"))
    }

    private static let temporary = [
        "/tmp/", "/private/tmp/", "/var/tmp/", "/private/var/tmp/", "/var/folders/", "/private/var/folders/",
        "/dev/null/", "/dev/stdout/", "/dev/stderr/", "/dev/fd/", "/dev/tty/",
    ]
}

/// The text as it shrinks: each write whose file is known, and each read
/// whose path is written out, is taken out; what is left decides.
private struct Reader {
    var text: String
    let project: UnreadProject?
    var targets: Set<String> = []
    var outside = false
    /// A pattern did not compile: nothing below can be trusted.
    var isBroken = false

    init(text: String, project: UnreadProject?) {
        self.text = text
        self.project = project
        written = text
    }

    /// The whole text, where names are looked up.
    private let written: String

    private static let literal = #"[rR]?(?:'[^'\\\n]*'|"[^"\\\n]*")"#
    private static let name = #"[A-Za-z_]\w*"#
    private static let path = #"(?:pathlib\.)?Path\(\s*"# + literal + #"\s*\)"#
    private static let target = "(" + literal + "|" + path + "|" + name + ")"
    private static let writeMode = #"(?:mode\s*=\s*)?['"](?:[wax][bt+]*|r[bt]*\+[bt]*)['"]"#
    /// Not a read when a `mode=` further on writes, or is a value.
    private static let readMode =
        #"(?:(?:mode\s*=\s*)?['"]r[bt]?['"]|(?:encoding|errors|newline)\s*=(?![^()\n]*\bmode\s*=(?!\s*['"]r[bt]?['"])))"#

    // MARK: Known writes and reads

    /// Calls that write the one file they name (group 1).
    private static let knownWrites = [
        #"(?<![\w.])(?:(?:io|codecs|gzip)\.)?open\(\s*(?:file\s*=\s*)?"# + target
            + #"\s*,\s*(?:[^()\n]*,\s*)?"# + writeMode + #"[^()\n]*\)"#,
        #"(?:pathlib\.)?Path\(\s*"# + target + #"\s*\)\.open\(\s*(?:[^()\n]*,\s*)?"# + writeMode + #"[^()\n]*\)"#,
        #"(?:pathlib\.)?Path\(\s*"# + target + #"\s*\)\.(?:write_text|write_bytes)\("#,
        #"(?<![\w.])("# + name + #")\.(?:write_text|write_bytes)\("#,
        #"(?<![\w.])("# + name + #")\.open\(\s*"# + writeMode + #"[^()\n]*\)"#,
        #"(?:\bfs\.|['"]\)\.|(?<![\w.]))(?:writeFile|appendFile)(?:Sync)?\(\s*"# + target + #"\s*(?=,)"#,
        #"(?:\bfs\.|['"]\)\.|(?<![\w.]))createWriteStream\(\s*"# + target + #"\s*(?=[,)])"#,
        // A copy into a named file: what it reads is left as it was.
        #"\bshutil\.copy(?:2|file|tree)?\(\s*(?:"# + literal + "|" + name + #")\s*,\s*"# + target + #"\s*(?=[,)])"#,
        #"\bsqlite3\.connect\(\s*"# + target + #"\s*(?=[,)])"#,
    ]

    mutating func takeOutKnownWrites() {
        for pattern in Self.knownWrites {
            replace(pattern) { reader, match in
                guard let files = reader.files(match[1]) else { return nil }
                var landed: Set<String> = []
                for file in files {
                    switch UnreadWriteScan.landing(file, project: reader.project) {
                    case .inside(let path): landed.insert(path)
                    case .temporary: break
                    case .outside:
                        reader.outside = true
                        return nil
                    }
                }
                reader.targets.formUnion(landed)
                return " "
            }
        }
    }

    /// Reads of a path written out, and started programs that only read or
    /// build: neither says where the program writes.
    mutating func takeOutReads() {
        replace(#"(?<![\w.])(?:(?:io|codecs|gzip)\.)?open\(\s*"# + Self.literal + #"\s*(?:\)|,\s*"# + Self.readMode
            + #"[^()\n]*\))"#) { _, _ in " " }
        replace(Self.path + #"\.(?:read_text|read_bytes|exists|is_file|is_dir|stat)\("#) { _, _ in " " }
        replace(#"\breadFile(?:Sync)?\(\s*"# + Self.literal) { _, _ in " " }
        let runs = #"\.(?:run|check_output|check_call|call|Popen)\(\s*"#
        for module in subprocessNames() {
            let call = #"(?<![\w.])"# + module + runs
            replace(call + #"\[([^\[\]]*)\]"#) { reader, match in
                let words = reader.all(Self.literal, in: match[1])
                let rest = words.reduce(match[1]) { $0.replacingOccurrences(of: $1, with: "") }
                guard rest.allSatisfy({ $0 == "," || $0.isWhitespace }) else { return nil }
                return Self.onlyReads(words.map(Self.unquoted)) ? " " : nil
            }
            replace(call + "(" + Self.literal + ")") { _, match in
                let line = Self.unquoted(match[1])
                guard line.contains(where: { ";&|<>$`(){}*?~\n".contains($0) }) == false else { return nil }
                return Self.onlyReads(line.split(separator: " ").map(String.init)) ? " " : nil
            }
        }
    }

    /// Commands that read, or that build and test the project as an agent
    /// may run them outright.
    private static func onlyReads(_ words: [String]) -> Bool {
        guard let head = words.first?.split(separator: "/").last.map(String.init) else { return false }
        let rest = Array(words.dropFirst())
        let readers: Set<String> = [
            "ls", "cat", "head", "tail", "wc", "grep", "rg", "echo", "date", "which", "pwd", "stat", "file", "uname",
            "ps", "pgrep", "du", "df", "id", "whoami", "hostname", "sw_vers", "true", "pytest",
        ]
        if readers.contains(head) { return true }
        let verbs: [String: Set<String>] = [
            "git": ["status", "log", "diff", "show", "rev-parse", "ls-files", "ls-tree", "blame", "grep", "describe",
                    "cat-file", "merge-base", "shortlog", "rev-list"],
            "swift": ["build", "test"], "cargo": ["build", "test", "check", "clippy"],
            "go": ["build", "test", "vet", "list"], "npm": ["test", "ls", "view"],
        ]
        guard let verb = rest.first, verbs[head]?.contains(verb) == true else { return false }
        return rest.contains { $0.hasPrefix("--output") || $0 == "-o" || $0.hasPrefix("--ext-diff") } == false
    }

    // MARK: What is left

    /// Signs that the rest writes, starts a program or loads code whose
    /// text rv does not see.
    private static let writers = [
        // A file opened to write, or in a mode the text does not show.
        #"\bopen\w*\((?:[^()]|\([^()]*\)){0,200}?,\s*"# + writeMode + #"|\bopen\w*\([^;]{0,300}?\)\s*,\s*"# + writeMode,
        #"(?<![\w.])open\(\s*[^,()\n]+,\s*(?!"# + readMode + #")|\bopen\([^;\n]*?\)\s*,\s*"# + name + #"\s*[,)]"#,
        #"\.open\(\s*(?!\)|"# + readMode + ")",
        #"=\s*open\b(?!\()|\b(?:ZipFile|TarFile)\b"#,
        #"write_text|write_bytes|writeFile|appendFile|createWriteStream|copyFile|\b(?:cp|rename|truncate|symlink|link|chmod|chown)Sync"#,
        #"\bfs\w*(?:/promises)?(?:['"]\))?\.(?:promises\.)?(?:cp|rename|truncate|symlink|link|chmod|chown|open|utimes|write|rm|unlink)"#,
        #"\bos\.(?:rename|renames|replace|symlink|link|chmod|chown|truncate|open|remove|unlink|rmdir|removedirs|exec|spawn|posix_spawn|system|popen|fork|startfile)"#,
        #"\bshutil\.(?!which|disk_usage|get_terminal_size)|\bftruncate|\.truncate\(|\bmmap\b|\binplace\b"#,
        // `Path.replace(new)`; a string's `replace` takes two values.
        #"\.replace\(\s*[^,()\n]*\)|\.rename\(|\.(?:chmod|symlink_to|hardlink_to|link_to)\("#,
        #"\bconnect\(|FileHandler|\bfilename\s*=|\burlretrieve\b|\bFileIO\b"#,
        // An XML tree writes itself to the file it is given.
        #"\b(?:ElementTree|minidom)\b[\s\S]*\.write(?:xml)?\("#,
        // Programs it starts.
        #"child_process|\bpopen|\bpty\.|exec(?:File)?Sync|\bspawn|\bsystem\s*\("#,
        // Code from elsewhere, or a call by a name the text hides.
        #"__import__|importlib|\bgetattr\(|\bglobals\(|\bexec\(|\beval\b|\bimport\(\s*[^'"]|\brequire\(\s*[^'"]"#,
        #"\bfrom\s+(?:shutil|subprocess|sqlite3)\s+import\b|\bfrom\s+os\s+import\s+(?!path\b|environ\b|getcwd\b|walk\b|listdir\b|sep\b)"#,
        #"\bimport\b[^\n;]*\b(?:os|shutil|sqlite3|builtins)\s+as\b"#,
        // Languages rv reads no modules of.
        #"\b(?:ruby|irb|perl|php|osascript|lua|Rscript|tclsh|deno|bun)\s+(?:-|<<|eval\b)"#,
        // The shell: a head or a file it reads at run time, a write to one.
        #"(?:^|[\n;&|]|\$\()\s*["']?(?:\$(?!\(\()|`)|(?:^|[\n;&|(])\s*(?:source|\.)\s"#,
        #"\b(?:mv|cp|rm|ln|install|rsync|ditto|truncate|tee|dd|patch)\s[^\n;&|]*\$|(?<![-=<])>{1,2}\s*["']?[^\s;&|"'()=]*\$"#,
    ]

    /// The same, for the body of a shell function.
    private static let functionWriters =
        #"\b(?:mv|cp|rm|ln|install|rsync|ditto|truncate|tee|dd|patch|git)\s|\bsed\s[^\n;&|]*\s-[A-Za-z]*i|(?<![0-9&=<-])>{1,2}(?!\s*(?:&|/dev/null|=))"#

    var mayWriteElsewhere: Bool {
        mutating get {
            if Self.writers.contains(where: { matches($0) }) { return true }
            if matches(#"\w[ \t]*\(\)[ \t]*\{"#), matches(Self.functionWriters) { return true }
            for module in subprocessNames() where matches(#"(?<![\w.])"# + module + #"\.(?!PIPE|DEVNULL|STDOUT)\w"#) {
                return true
            }
            return loadsUnknownCode()
        }
    }

    private static let pythonModules: Set<String> = [
        "abc", "argparse", "array", "ast", "base64", "bisect", "calendar", "codecs", "collections", "colorsys",
        "configparser", "contextlib", "copy", "csv", "dataclasses", "datetime", "decimal", "difflib", "email", "enum",
        "fnmatch", "fractions", "functools", "getpass", "glob", "gzip", "hashlib", "heapq", "html", "inspect", "io",
        "ipaddress", "itertools", "json", "locale", "math", "mimetypes", "operator", "os", "pathlib", "platform",
        "plistlib", "pprint", "random", "re", "secrets", "shlex", "shutil", "signal", "sqlite3", "stat", "statistics",
        "string", "struct", "subprocess", "sys", "tempfile", "textwrap", "time", "tokenize", "tomllib", "traceback",
        "types", "typing", "unicodedata", "urllib", "uuid", "warnings", "xml", "zlib", "zoneinfo", "__future__",
    ]
    private static let nodeModules: Set<String> = [
        "assert", "buffer", "crypto", "events", "fs", "fs/promises", "os", "path", "perf_hooks", "process",
        "querystring", "readline", "stream", "string_decoder", "timers", "url", "util", "zlib",
    ]

    /// An import of a module not known to write only through the calls above.
    private mutating func loadsUnknownCode() -> Bool {
        if matches(#"\bpython|\bpypy"#) {
            let lists = groups(
                #"(?:^|[;'"\n:])[ \t]*import[ \t]+("# + Self.name + #"[\w. ,\t]*?)[ \t]*(?=$|[;\n#'"])"#)
            let named = lists.flatMap { $0.split(separator: ",") }
                .compactMap { $0.split(whereSeparator: { " \t.".contains($0) }).first.map(String.init) }
            let from = groups(#"(?:^|[;'"\n:])[ \t]*from[ \t]+([\w.]+)[ \t]+import\b"#)
                .map { String($0.prefix(while: { $0 != "." })) }
            if (named + from).contains(where: { Self.pythonModules.contains($0) == false }) { return true }
        }
        if matches(#"\bnode\b"#) {
            let named = groups(#"(?:\bfrom|\bimport|\brequire\()\s*\(?\s*['"]([^'"\n]+)['"]"#)
                .map { $0.hasPrefix("node:") ? String($0.dropFirst(5)) : $0 }
            if named.contains(where: { Self.nodeModules.contains($0) == false }) { return true }
        }
        return false
    }

    /// The names `subprocess` goes by.
    private mutating func subprocessNames() -> [String] {
        let aliases = groups(#"\bimport\b[^\n;]*\bsubprocess[ \t]+as[ \t]+("# + Self.name + ")", in: written)
        return ["subprocess"] + aliases
    }

    /// Whether what is left names a folder outside the project.
    var namesOutside: Bool {
        mutating get {
            if matches(#"\bpardir\b|\bpw_dir\b|expandvars|cwd\(\)\)?\s*\.parent|dirname\(\s*(?:os\.getcwd|process\.cwd)"#)
                || matches(#"\b(?:walk|r?glob|scandir|listdir|Path|chdir|readdirSync)\(\s*['"]/['"*]"#)
                || matches(#"(?<![\w./])\.git/\w"#)
                || matches(#"\benviron\b[^\n]{0,8}\bHOME\b|\bgetenv\(\s*['"]HOME\b|\benv\.HOME\b|\bhomedir\(|\bPath\.home\b|\bexpanduser\("#)
            { return true }
            let place = #"(?:/(?:Users|home|root|Volumes|mnt|media|srv|Applications|private|var|opt)(?=[/'"])|~/|\$HOME/|\$\{HOME\}/|\.\.(?=[/'"]))"#
            let found = groups(#"(?<![\w./~$}-])("# + place + #"[^\s'"`;|&<>(){},\\]*)"#, skippingHeads: true)
            return (found + assignedPaths() + calledPaths()).contains { UnreadWriteScan.landing($0, project: project) == .outside }
        }
    }

    /// A path from the root, outside the system's folders, checked beside
    /// a write.
    private static let rooted =
        #"/(?!(?:usr|bin|sbin|lib\w*|etc|dev|proc|sys|nix|System|Library)\b)[^\s"'`;|&<>(){},\\:]++"#

    /// Paths the shell hands a program in a name (`OUT=/data/x python3 -c …`),
    /// under any root: before the program's own text a leading `/` is a path,
    /// not a route or a regex. Not a search list (`PATH=/a:/b`).
    private mutating func assignedPaths() -> [String] {
        let program = groups(#"^([\s\S]*?)(?:<<|\s-(?:c|e|p|-eval|-print)\b)"#, in: written).first
        return groups(#"(?:^|[\s;&|(])[A-Za-z_]\w*=["']?("# + Self.rooted + ")(?!:)", in: program ?? written)
    }

    /// Paths, under any root, in what takes a file: a call, a command, a
    /// redirect. A path in any other string may be a route (`'/api/users'`).
    private mutating func calledPaths() -> [String] {
        let call = #"(?:\b(?:open\w*|join|Path|move|copy\w*|cp|cpSync|rename\w*|os\.replace|symlink\w*|link\w*|truncate\w*|chdir|makedirs|mkdir\w*|urlretrieve|FileIO|ZipFile|TarFile|createWriteStream|writeFile\w*|appendFile\w*|to_\w+|save\w*|dump\w*))\([^()\n]*?"#
        let command = #"(?:mv|cp|rm|ln|install|rsync|ditto|truncate|tee|dd|patch|touch|mkdir)"#
        let text = #"[rRbBfFuU]{0,2}["'`]("# + Self.rooted + ")"
        var found = groups(call + text) + groups("[\"']" + command + #"["']\s*,[^\]\n]{0,2000}?"# + text)
            + groups(#"\b"# + command + #"\s[^\n;&|]{0,2000}?(?<=[\s"'=])("# + Self.rooted + ")")
            + groups(#"(?<![0-9&=<-])>{1,2}\s*["']?("# + Self.rooted + ")")
        // A name set to such a path, then given to a call.
        let set = #"(?<![\w.])("# + Self.name + #")\s*=\s*[rR]?["']"# + Self.rooted + #"["']"#
        let names = Set(groups(set, in: written))
        // Too many to look up one by one: each counts.
        for name in names where names.count > 40 || matches(call + #"(?<![\w.])"# + name + #"\b"#) {
            found += groups(#"(?<![\w.])"# + name + #"\s*=\s*[rR]?["']("# + Self.rooted + ")", in: written)
        }
        return found
    }

    // MARK: Names

    /// The files `expression` may name, or nil when the text does not say.
    private mutating func files(_ expression: String) -> [String]? {
        if let literal = pathLiteral(expression) { return [literal] }
        guard matches("^" + Self.name + "$", in: expression) else { return nil }
        let name = #"(?<![\w.])"# + expression + #"\b"#
        // Everything that may set it, each of which must be read below.
        let bindings = count(name + #"\s*(?:=(?!=)|:=|[-+*/|&%]=)"#)
            // `p: str = …`, a parameter list over several lines, `({p}) =>`.
            + count(#"(?:^|[\n;])[ \t]*"# + expression + #"\s*:\s*[^=\n]+=(?!=)"#)
            + count(#"\b(?:def\s+\w+|function\b\s*\w*)\s*\([^)]*?"# + name)
            + count(#"\{[^{}()]*?"# + name + #"[^{}()]*\}[^()\n]*\)?\s*=>"#) + count(#"\bfor\b[^\n]*?"# + name + #"[^\n]*?\bin\b"#)
            + count(name + #"\s+of\b"#) + count(#"\bas\s+"# + expression + #"\b"#)
            + count(#"\b(?:def|lambda|function|global|nonlocal|import)\b[^:\n]*"# + name)
            + count(#"(?:^|[\n;])[ \t(\[]*[\w, \t]*"# + name + #"\s*,[^\n=(]*=(?!=)"#) + count(name + #"\)?\s*=>"#)
        guard bindings > 0 else { return nil }
        var files: [String] = []
        var read = 0
        let value = "(" + Self.literal + "|" + Self.path + ")"
        for found in groups(
            #"(?:^|[\n;'"])[ \t]*(?:(?:const|let|var)\s+)?"# + expression + #"\s*=\s*"# + value + #"[ \t]*(?=$|[\n;#])"#,
            in: written)
        {
            guard let literal = pathLiteral(found) else { return nil }
            files.append(literal)
            read += 1
        }
        let list = #"[\[(]\s*("# + Self.literal + #"(?:\s*,\s*"# + Self.literal + #")*)\s*,?\s*[\])]"#
        for loop in [#"\bfor\s+"# + expression + #"\s+in\s+"#, #"\b(?:const|let|var)\s+"# + expression + #"\s+of\s+"#] {
            for found in groups(loop + list, in: written) {
                files += all(Self.literal, in: found).map(Self.unquoted)
                read += 1
            }
        }
        let sorted = #"\bfor\s+"# + expression + #"\s+in\s+(?:sorted\(\s*)?"#
        for found in groups(sorted + #"(?:glob\.)?i?glob\(\s*("# + Self.literal + #")\s*(?:,\s*recursive\s*=\s*True\s*)?\)"#, in: written) {
            files.append(Self.unquoted(found))
            read += 1
        }
        for (deep, call) in [(false, "glob"), (true, "rglob")] {
            for found in groups(sorted + "(" + Self.path + #"\."# + call + #"\(\s*"# + Self.literal + #")\s*\)"#, in: written) {
                let parts = all(Self.literal, in: found).map(Self.unquoted)
                guard parts.count == 2 else { return nil }
                files.append(parts[0] + (deep ? "/**/" : "/") + parts[1])
                read += 1
            }
        }
        return read == bindings ? files : nil
    }

    private mutating func pathLiteral(_ expression: String) -> String? {
        if matches("^" + Self.literal + "$", in: expression) { return Self.unquoted(expression) }
        guard matches("^" + Self.path + "$", in: expression) else { return nil }
        return all(Self.literal, in: expression).first.map(Self.unquoted)
    }

    private static func unquoted(_ literal: String) -> String {
        let bare = literal.drop(while: { $0 == "r" || $0 == "R" })
        return String(bare.dropFirst().dropLast())
    }

    // MARK: Patterns

    /// Nil marks the scan broken, which reads as `anywhere`.
    private mutating func regex(_ pattern: String) -> NSRegularExpression? {
        do {
            return try EngineRegex(pattern).regex()
        } catch {
            isBroken = true
            return nil
        }
    }

    private mutating func matches(_ pattern: String, in other: String? = nil) -> Bool {
        let subject = other ?? text
        return regex(pattern)?.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject)) != nil
    }

    private mutating func count(_ pattern: String) -> Int {
        regex(pattern)?.numberOfMatches(in: written, range: NSRange(written.startIndex..., in: written)) ?? 0
    }

    /// The first group of every match. `skippingHeads` leaves out a path
    /// that is the program a command runs (`/Users/me/.venv/bin/python -`).
    private mutating func groups(_ pattern: String, in other: String? = nil, skippingHeads: Bool = false) -> [String] {
        let subject = other ?? text
        guard let regex = regex(pattern) else { return [] }
        return regex.matches(in: subject, range: NSRange(subject.startIndex..., in: subject)).compactMap { match in
            guard let range = Range(match.range(at: 1), in: subject) else { return nil }
            if skippingHeads {
                let before = subject[..<range.lowerBound].last(where: { $0 != " " && $0 != "\t" })
                if before == nil || before.map({ "\n;&|".contains($0) }) == true { return nil }
            }
            return String(subject[range])
        }
    }

    private mutating func all(_ pattern: String, in subject: String) -> [String] {
        groups("(" + pattern + ")", in: subject)
    }

    /// Replaces each match `take` answers for; nil leaves it.
    private mutating func replace(_ pattern: String, _ take: (inout Reader, [String]) -> String?) {
        guard let regex = regex(pattern) else { return }
        let subject = text
        var out = ""
        var from = subject.startIndex
        for match in regex.matches(in: subject, range: NSRange(subject.startIndex..., in: subject)) {
            guard let whole = Range(match.range, in: subject) else { continue }
            let parts = (0..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: subject).map { String(subject[$0]) } ?? ""
            }
            guard let with = take(&self, parts) else { continue }
            out += subject[from..<whole.lowerBound] + with
            from = whole.upperBound
        }
        text = out + subject[from...]
    }
}
