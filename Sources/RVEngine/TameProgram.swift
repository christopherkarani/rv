import Foundation

/// Whether every interpreter program in a command rv could not read
/// through is provably tame: it starts no process, uses no network, runs no
/// code it builds or reads, and names no path outside the folder it runs in
/// (relative paths only, `/tmp` aside). A word scan cannot gate such code
/// (`'.z'+'shrc'`, `['rm','-rf',p]` spell around any word list), so the
/// lean list's unread run (`LeanStops.cantCheck`) asks this positive proof
/// of each program instead (Chris, 19 Dec 2026).
///
/// The programs are the bodies of heredocs an interpreter reads and the
/// `-c`/`-e` arguments of interpreters on the line. An interpreter whose
/// program rv cannot place (a script file, stdin from a pipe, a heredoc
/// whose body has no sure place) is no proof: the result names why.
public enum TameProgram {
    /// Nil when every program on `raw` is tame (or there is none), else why not.
    public static func unproven(in raw: String) -> String? {
        var programs: [String] = []
        // Heredocs, one after another: each search starts past the last body.
        var rest = Substring(raw)
        var heredocHeads = 0
        while let heredoc = locateHeredoc(String(rest)) {
            let text = String(rest)
            guard let range = heredoc.bodyRange else {
                return interpreterHolds(heredoc.header) ? "its program's place is unclear" : nil
            }
            if interpreterHolds(heredoc.header) {
                programs.append(String(text[range]))
                heredocHeads += 1
            }
            let consumed = text.distance(from: text.startIndex, to: range.upperBound)
            rest = rest.dropFirst(consumed)
        }
        var heredocReaders = 0
        for launched in launchedCommandHeads(raw) {
            guard launched.headIsDynamic == false else { continue }
            let name = commandName(launched.head)
            guard Self.isInterpreter(name) else { continue }
            if launched.truncated { return "rv could not read all of \(name)'s words" }
            switch inlineProgram(launched, name: name) {
            case .program(let text):
                programs.append(text)
            case .heredoc:
                heredocReaders += 1
            case .module(let module):
                guard tameModules.contains(module) else { return "it runs the module \(module)" }
            case .elsewhere(let why):
                return why
            }
        }
        if heredocReaders > heredocHeads { return "its program's place is unclear" }
        for program in programs {
            if let why = untame(program) { return why }
        }
        return nil
    }

    static func isInterpreter(_ name: String) -> Bool {
        interpreterPrefixes.contains { name == $0 || (name.hasPrefix($0) && name.dropFirst($0.count).allSatisfy { $0.isNumber || $0 == "." }) }
    }

    private static let interpreterPrefixes = [
        "python", "pypy", "node", "nodejs", "deno", "bun", "ruby", "irb", "perl", "php", "osascript", "lua",
        "Rscript", "tclsh", "wish", "julia",
    ]

    /// Modules `python -m` may run: they read and print.
    private static let tameModules: Set<String> = ["json.tool", "py_compile", "tokenize", "ast", "tabnanny"]

    private enum Placed {
        case program(String)
        case heredoc
        case module(String)
        case elsewhere(String)
    }

    private static func inlineProgram(_ launched: LaunchedCommand, name: String) -> Placed {
        let words = Array(launched.guardArgv.dropFirst())
        var index = 0
        while index < words.count {
            let word = words[index]
            index += 1
            if word.hasPrefix("<<") { return .heredoc }
            if word == "-" { break }
            guard word.hasPrefix("-"), word.count > 1 else {
                return .elsewhere("it runs the script \(word), which rv does not read")
            }
            if programFlags.contains(word) || (word.hasPrefix("-") && !word.hasPrefix("--")
                && word.dropFirst().allSatisfy({ "IEsSBuOqbdRxnplaw".contains($0) || $0 == "c" || $0 == "e" })
                && (word.last == "c" || word.last == "e"))
            {
                guard index < words.count else { return .elsewhere("its program is missing") }
                return .program(words[index])
            }
            if word == "-m" {
                guard index < words.count else { return .elsewhere("its module is missing") }
                return .module(words[index])
            }
            // Flags that only quiet or isolate the interpreter.
            if quietFlags.contains(word) { continue }
            return .elsewhere("it runs \(name) \(word), which rv does not model")
        }
        // `python3 -` or a bare interpreter reads its program from stdin.
        if launched.argv.contains(where: { $0.hasPrefix("<<") }) { return .heredoc }
        return .elsewhere("it runs what \(name) reads from its input")
    }

    private static let programFlags: Set<String> = ["-c", "-e", "-E", "--eval", "-p", "--print", "-r"]
    private static let quietFlags: Set<String> = [
        "-I", "-E", "-s", "-S", "-B", "-u", "-O", "-OO", "-q", "-W", "-X", "--no-warnings", "-w",
    ]

    /// Whether the line that opens a heredoc hands it to an interpreter.
    private static func interpreterHolds(_ header: String) -> Bool {
        guard let line = header.split(separator: "\n", omittingEmptySubsequences: false).last,
              let operatorAt = line.range(of: "<<")
        else { return false }
        let before = line[..<operatorAt.lowerBound]
        let command = before.split(whereSeparator: { ";&|({".contains($0) }).last ?? before[...]
        let words = command.split(whereSeparator: { $0 == " " || $0 == "\t" })
            .drop(while: { $0.contains("=") && $0.first != "-" })
        guard let head = words.first else { return false }
        return isInterpreter(String(head.split(separator: "/").last ?? head))
    }

    /// Why `program` is not tame, or nil when it is.
    static func untame(_ program: String) -> String? {
        guard program.utf8.count <= HardStopScan.maxScanned else { return "its program is too long to read" }
        let range = NSRange(program.startIndex..., in: program)
        for (reason, pattern) in checks {
            guard let pattern else { return "the check could not run" }
            if pattern.firstMatch(in: program, range: range) != nil { return reason }
        }
        return nil
    }

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        // swallow: a constant pattern; a nil pattern makes `untame` report a hit.
        try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
    }

    private static let checks: [(String, NSRegularExpression?)] = [
        (
            "its program starts other programs",
            regex(
                #"subprocess|\bos\.(?:system|popen|exec\w*|spawn\w*|fork|kill\w*|startfile|posix_spawn\w*)|\bpty\b|multiprocessing|child_process|\bexecSync|\bspawn|\bexecFile|\bsystem\s*\(|\bexec\s*\(|`|%x|IO\.popen|Open3|Kernel\.|Process\.|\bfork\b|do shell script|do script|Deno\.(?:run|Command)|Bun\.spawn|\bpcntl_|shell_exec|passthru|proc_open|\bkill\b"#)
        ),
        (
            "its program uses the network",
            regex(
                #"urllib|urlopen|urlretrieve|requests|httpx|aiohttp|http\.client|\bhttp\b|https?:|socket|ftplib|smtplib|telnetlib|paramiko|\bfetch\s*\(|axios|XMLHttpRequest|\bnet\b|\bdgram\b|\btls\b|Net::|open-uri|LWP|curl_|fsockopen|WebSocket"#)
        ),
        (
            "its program runs code it builds or reads",
            regex(
                #"\beval\b|(?<![.\w])compile\s*\(|__import__|importlib|\bgetattr\b|\bsetattr\b|__builtins__|\bglobals\s*\(|\blocals\s*\(|\bvars\s*\(|pickle|marshal|shelve|\bcode\.|\brunpy\b|ctypes|cffi|new\s+Function|\bvm\b|require\s*\(\s*[^'"\s]|import\s*\(\s*[^'"\s]|\.(?:public_)?send\s*\(\s*:|instance_eval|class_eval|(?<![.\w])method\s*\(|const_get|(?<![.\w])load\s*\(|require_relative|\brequire\s+[^'"\s]"#)
        ),
        (
            "its program builds a name from pieces",
            regex(#"['"]\s*\+\s*['"]|\[\s*['"][^'"\]]*['"]\s*\+|\+\s*['"][^'"]*['"]\s*\]|\bchr\s*\(|fromCharCode|\\x(?:2[fF]|7[eE])|\\u00(?:2[fF]|7[eE])|\\0?57|\\176|b64decode|base64|codecs|rot13|fromhex|\.decode\s*\(\s*['"](?:hex|base64)|\[::-1\]|\.reverse\s*\(|(?<!split\()(?<!rsplit\()['"]/['"]"#)
        ),
        (
            "its program reaches outside the folder it runs in",
            regex(
                #"expanduser|expandvars|Path\.home|\bhome\s*\(|homedir|\bHOME\b|os\.environ|process\.env|\bENV\b|getenv|\$_ENV|['"]~|~/|\.\./|['"]\.\.['"]|\bchdir\b|\bDir\.|['"]/(?!tmp/|private/tmp/|dev/(?:null|stdout|stderr)['"])[A-Za-z0-9_.~$]|\bsymlink|\blink\s*\(|\brename|os\.sep|abspath|realpath|\.resolve\s*\(|getcwd|\bcwd\s*\(|\.parents?\b|__dirname|__file__|\bglob\s*\(\s*['"]\*\*"#)
        ),
    ]
}
