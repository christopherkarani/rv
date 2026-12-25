import Foundation
import RVDomain

/// A text scan for what undo cannot take back, run over a command whose
/// program rv could not read whole (an interpreter's `-c` or heredoc
/// program, a shell payload, a head rv cannot name). Like a fallback
/// scan: the command runs unless the scan hits, and a hit stops it with the
/// reason returned.
///
/// What a copy of the project does not hold counts too: a program whose
/// text names a folder outside the project beside a write rv cannot place
/// (`UnreadWriteScan`), and what only a remote or git itself holds (cloud
/// resources, databases, stashes).
///
/// The scan reads the whole text, program bodies and string literals
/// included, so it is broad on purpose: a word in a string counts as much
/// as a call. Text past `maxScanned` is not read, which is a hit: nothing
/// runs on text nobody looked at.
public enum HardStopScan {
    /// Bytes read at most; past this the scan reports `tooLong`.
    public static let maxScanned = 256 * 1024

    /// The first hard stop in `text`, or nil when none shows. `project` is
    /// the repository a copy is kept of; with none, only the temp folders
    /// and relative paths count as inside.
    public static func hit(in text: String, project: UnreadProject? = nil) -> String? {
        guard text.utf8.count <= maxScanned else { return "too long to read" }
        do throws(PatternCompileError) {
            if let reason = try hit(in: text, checks: checks) { return reason }
            if let reason = try hit(in: spokenAsShell(text), checks: remoteChecks) { return reason }
        } catch {
            return "the scan could not run"
        }
        let scan = UnreadWriteScan(text, project: project)
        return scan.writesOutside || scan.mayReachOutside ? "changes files outside the project" : nil
    }

    /// What `text` may change in the project, for the copy kept before it
    /// runs.
    public static func writes(in text: String, project: UnreadProject?) -> UnreadWrites {
        UnreadWriteScan(text, project: project).writes
    }

    /// `text` with a program's argument lists read as the command they run:
    /// `['terraform', 'destroy']` as `terraform destroy`.
    private static func spokenAsShell(_ text: String) throws(PatternCompileError) -> String {
        try EngineRegex.spokenMark.replacing(
            in: try EngineRegex.spokenListComma.replacing(in: text, with: " "), with: " ")
    }

    private static func hit(in text: String, checks: [Check]) throws(PatternCompileError) -> String? {
        for check in checks {
            guard try check.pattern.firstMatch(in: text) != nil else { continue }
            if let second = check.with, try second.firstMatch(in: text) == nil { continue }
            return check.reason
        }
        return nil
    }

    /// Every pattern the scan reads with, for `EngineRegex.catalog`: a
    /// check's reason, where it stands, and the pattern.
    static var catalog: [(name: String, regex: EngineRegex)] {
        (checks + remoteChecks).enumerated().flatMap { index, check in
            [("hardStop \(index) \(check.reason)", check.pattern)]
                + (check.with.map { [("hardStop \(index) \(check.reason), with", $0)] } ?? [])
        }
    }

    private struct Check {
        let reason: String
        let pattern: EngineRegex
        /// A second pattern the text must also hold, when the first alone
        /// is common in harmless code (`base64` decoding, network calls).
        let with: EngineRegex?

        /// `^` and `$` match at every line, not only the text's ends.
        init(_ reason: String, _ pattern: String, with second: String? = nil) {
            self.reason = reason
            self.pattern = EngineRegex("(?m:\(pattern))")
            with = second.map { EngineRegex("(?m:\($0))") }
        }
    }

    /// Home's dotfiles, keys and agent settings, rv's own files, and the
    /// system's folders: a write to any of these is past what a copy of
    /// the project brings back.
    private static let kept = #"(?:\.zshrc|\.zshenv|\.zprofile|\.zlogin|\.bashrc|\.bash_profile|\.bash_login|\.profile\b|\.ssh/|\.ssh\b|\.aws/|\.gnupg|\.netrc|\.npmrc|\.pypirc|\.docker/config|\.kube/config|\.config/gh|\.git-credentials|\.gitconfig|Keychains|\.config/rv|\.local/bin\b|LaunchAgents|LaunchDaemons|dev\.rv\.|\.claude/settings|\.claude\.json|\.codex/|\.cursor/|\.gemini/|/etc/|/usr/|/System/|/Library/)"#

    /// Home's keys and logins, read or written: every path in the secret
    /// path catalog (what `cat` of it stops on), plus the Keychain tool.
    static let secrets: String = {
        let names = SecretPathCatalog.dayOne.rules.map { rule -> String in
            switch rule.kind {
            case .basename(let name):
                // A name in a path or a string: `".npmrc"`, `/id_rsa`;
                // a dot name also after a space (`cat .env`).
                let before = name.hasPrefix(".") ? #"(?<=[/'"\s])"# : #"(?<=[/'"])"#
                return before + NSRegularExpression.escapedPattern(for: name) + #"(?![\w.-])"#
            case .envVariant:
                return #"(?<=[/'"\s])\.env\.(?!(?:example|sample|template)\b)[\w-]"#
            case .homeSuffix(let parts), .hostAuth(let parts):
                return #"(?<![\w.-])"# + NSRegularExpression.escapedPattern(for: parts.joined(separator: "/"))
                    + #"(?![\w-])"#
            }
        }
        return (names + [#"\bsecurity\s+(?:find|dump)-"#, #"['"]security['"]\s*,\s*['"](?:find|dump)-"#])
            .joined(separator: "|")
    }()

    /// Launchers before the program a pipe feeds (`| uv run bash`).
    private static let starter = #"(?:(?:(?:uv|poetry|pipenv|pdm|hatch|rye|rv|conda)\s+run|bundle\s+exec|setsid|flock\s+\S+|stdbuf\s+\S+)\s+(?:-\S+\s+)*)*"#

    private static let checks: [Check] = [
        // Deletes: rm with a recursive or force flag, wherever it stands
        // (`$(printf rm) -rf ~/x` too), and each language's tree delete.
        Check("deletes files", #"\brm\s+(?:-[A-Za-z]*\s+)*-[A-Za-z]*[rRf]"#),
        Check("deletes files", #"\s-[A-Za-z]*(?:r[A-Za-z]*f|f[A-Za-z]*r)[A-Za-z]*\s+["']?(?:~|/|\$\{?HOME)"#),
        // Any rm another program runs (`find … -exec rm`, `xargs rm`), or
        // one whose operand is home, an absolute path or a value.
        Check("deletes files", #"(?:-exec|-execdir|-ok|-okdir|\bxargs)\b[^\n;&|]*\brm\b|\brm\s+[^\n;&|]*(?:~|\$|/Users/|/home/|/root|\s/)"#),
        Check("moves or overwrites home's files", #"\b(?:mv|cp|rsync|ditto|ln|install|truncate|dd)\b[^\n;&|]*\s["']?(?:~|\$\{?HOME|/Users/|/home/|/root)"#),
        Check(
            "deletes files",
            #"rmtree|removedirs|remove_tree|rm_rf|rm_r\b|FileUtils\.rm|rmSync|rmdirSync|fs\.rm\b|promises\.rm\b|os\.remove|os\.unlink|\.unlink\(|\bunlink\s*\(|["']unlink["']|unlinkSync|File\.delete|\brmdir\b|find\b[^\n]*-delete|shred\b|\bsrm\b"#),
        // Disk, system and other people's processes.
        Check(
            "changes the disk or the system",
            #"\bmkfs|\bdd\s+[^\n]*of=|diskutil\s+(?:erase|partition|zero|unmount)|\bsudo\s|\bdoas\s|['"]sudo['"]|(?:^|[;&\n(]|\|\s)\s*(?:sudo\s+)?(?:shutdown|reboot|halt)\s|['"](?:shutdown|reboot|halt)['"]\s*[,\]]|chmod\s+-R|chown\s+-R|:\(\)\s*\{"#),
        // A download run as code.
        Check("runs a download", #"(?:curl|wget)\b[^\n]*\|\s*(?:sudo\s+)?(?:ba|z|da|k)?sh\b"#),
        Check("runs a download", #"(?:curl|wget)\b[^\n]*\|\s*"# + starter + #"(?:python[0-9.]*|node|ruby|perl)\b"#),
        Check("runs a download", #"[$<]\(\s*(?:curl|wget)\b"#),
        Check("pipes text to a shell", #"\|\s*"# + starter + #"(?:\S*/)?(?:env\s+(?:-\S+\s+)*)?(?:ba|z|da|k|fi|c|tc)?sh\b"#),
        // History that leaves the machine.
        Check(
            "rewrites git history or a remote",
            #"git\s+[^\n]*\bpush\b[^\n]*(?:--force|\s-f\b|--delete|\s\+)|git\s+[^\n]*\breset\s+--hard|git\s+[^\n]*\bclean\s+-[A-Za-z]*f|git\s+[^\n]*\bbranch\s+-D|git\s+[^\n]*\bfilter-(?:branch|repo)"#),
        // A write to home's settings, keys, rv's files or the system: the
        // path beside any write in the text, since a program may keep the
        // path in a name and write through it lines later.
        Check(
            "writes to home's settings, keys or rv's own files", kept,
            with: #"(?<![0-9&])>{1,2}(?!\s*&|\s*/dev/null)|\btee\b|(?:^|[\s;&|(])(?:cp|mv|ln|install|rsync|ditto|truncate|touch|chmod|chown|chflags|xattr|unlink|rm|plutil)\s|sed\s+-[A-Za-z]*i|perl\s+-[A-Za-z]*i|defaults\s+write|['"][wax]\+?b?['"]|write_text|write_bytes|\.write\(|writeFile|appendFile|createWriteStream|copyFile|shutil\.|os\.(?:rename|replace|symlink|chmod|remove|unlink|makedirs|mkdir)|symlink|rename|File\.(?:write|open)|IO\.write|FileUtils|>>|urlretrieve|urlopen|requests\.get|\bfetch\(|extractall|unpack_archive|\bcurl\b|\bwget\b"#),
        Check(
            "stops or changes rv",
            #"(?:kill|pkill|killall)\b[^\n;&|]*\brvd?\b|launchctl['",\s]+(?:bootout|unload|remove|disable|kill|stop)|\brv\s+(?:uninstall|pause|observe\s+(?:on|off)|setup|policy|allow|unlock|packs|protect|config\s+(?:set|edit|reset)|mcp\s+(?:add|remove|trust)|keys|secrets|auth)\b|\bpkill\b|\bkillall\b|\bkill\s+-(?:9|KILL|TERM|STOP)"#),
        // Secrets leaving: a network call beside a secret's name.
        Check(
            "may send a secret off the machine",
            #"requests\.(?:post|put|patch)|urlopen|urllib|http\.client|httpx|aiohttp|\bfetch\(|axios|XMLHttpRequest|\bcurl\b|\bwget\b|\bnc\b|\bncat\b|\bscp\b|\brsync\b|\bftp\b|smtplib|socket\."#,
            with: #"(?i)\.env\b|secret|token|passw|api[_-]?key|credential|private[_-]?key|keychain|security\s+find-|printenv|os\.environ|process\.env|ENV\[|\.ssh/|id_rsa|id_ed25519|\.aws/"#),
        // Code hidden from the reader, then run.
        Check(
            "runs hidden code",
            #"b64decode|base64\s+-[dD]|base64\s+--decode|fromhex|(?:\\x[0-9A-Fa-f]{2}){4,}|(?:\\[0-7]{3}){4,}|\bchr\(|fromCharCode|\batob\(|codecs\.decode|rot13|marshal\.loads|zlib\.decompress|\bxxd\s+-r"#,
            with: #"\bexec\b|\beval\b|os\.system|popen|spawn|subprocess|child_process|Function\(|\bcompile\(|__import__|\|\s*(?:ba|z|da|k)?sh\b"#),
        Check("runs hidden code", #"getattr\(\s*__import__|__import__\(\s*['"]os|__builtins__|importlib\.import_module\(\s*[^'"]"#),
        Check("runs hidden code", #"\beval\s+["']?\$"#),
        // Code read at run time: a program from stdin, a file or a name,
        // run through exec/eval, an interactive interpreter, a preload, a
        // module by path, or a sed replacement run as a command.
        Check(
            "runs code rv cannot see",
            #"\bexec\s*\(\s*(?!['"])|\beval\s*\(\s*(?!['"])|method\(\s*:ev|instance_eval|class_eval|\.call\(\s*STDIN|STDIN\.read|pickle\.loads?|marshal\.loads?|\bshelve\b|code\.interact|\brunpy\b|new\s+Function|\bvm\.(?:run|Script|compile)"#),
        Check(
            "runs code rv cannot see",
            #"(?:python[0-9.]*|pypy[0-9.]*|node|ruby|irb|perl|php)\s+(?:-[A-Za-z]+\s+)*-[A-HJ-Za-hj-z]*i\b"#),
        Check(
            "runs code rv cannot see",
            #"(?:python[0-9.]*|pypy[0-9.]*|node|ruby|perl|php|bash|zsh|dash|ksh|sh)\b[^\n|;&]*\s(?:-[A-Za-z]*[ce]|--eval|-p|--print)\s+["']?\$"#),
        Check(
            "runs code rv cannot see",
            #"node\b[^\n|;&]*\s(?:-r|--require|--import|--loader|--experimental-loader)\s|\bimport\s*\(?\s*["'](?:\.{0,2}/|[^"'\n]*\.\./|data:|file:|https?:)|require\(\s*["'](?:\.{0,2}/|[^"'\n]*\.\./)"#),
        Check("runs code rv cannot see", #"\bsed\b[^\n|;&]*\bs([^\w\s\\])[^\n]*?\1[^\n]*?\1[gpiIm0-9]*e"#),
        // A shell command built from pieces at run time.
        Check(
            "runs a command built from pieces",
            #"(?:os\.system|os\.popen|subprocess\.\w+|execSync|spawnSync|execFileSync|\bsystem)\s*\(\s*[^)\n]*(?:['"]\s*\+|\+\s*['"]|\bf['"]|%\s*\(|\.format\(|\$\{)"#),
        Check("unpacks an archive", #"extractall|unpack_archive|\.extract\(|tarfile\.open"#),
        // Programs rv runs after a copy of the project, whatever words they
        // are spelled with (Chris, 21 Dec 2026): a copy of the project
        // brings back nothing a program does in your home folder, to
        // another process, or with code it fetched.
        Check(
            "changes or sends your home folder's files",
            #"expanduser|Path\.home\(|homedir\(|Dir\.home|\$ENV\{HOME\}|getenv\(\s*["']HOME|environ(?:\.get\(|\[)\s*["']HOME|process\.env\.HOME|ENV\[\s*["']HOME|NSHome(?:Directory)|homeDirectory"#,
            with: #"['"][wax]\+?b?['"]|write_text|write_bytes|\.write\(|writeFile|appendFile|createWriteStream|copyFile|shutil\.|os\.(?:rename|replace|symlink|chmod|remove|unlink|rmdir|makedirs|mkdir|system|popen|exec)|\bunlink|symlink|rename|File\.(?:write|open|delete)|IO\.write|FileUtils|subprocess|child_process|exec(?:File)?Sync|spawn|\bsystem\s*\(|urlopen|urlretrieve|requests\.|\bfetch\(|\bcurl\b|\bwget\b|http\.client|socket\."#),
        Check(
            "runs a command that deletes, rewrites history or stops rv",
            #"['"](?:rm|rmdir|shred|launchctl|pkill|killall|kill|dd|mkfs|diskutil|sudo)['"]\s*,|['"]git['"]\s*,[^\]\n]*['"](?:--force[\w-]*|-f|--delete|--hard|-D|filter-branch|filter-repo)['"]|['"]rvd?['"]\s*,\s*['"](?:uninstall|pause|observe|setup|policy|allow|unlock|packs|protect|config|mcp|keys|secrets|auth)['"]"#),
        Check("stops a process", #"\bos\.kill\(|\bprocess\.kill\(|Process\.kill\(|\bos\.killpg\("#),
        // A read of home's keys and logins: once the agent has read one,
        // no copy takes it back, so a program that names one stops as
        // `cat ~/.ssh/id_rsa` does.
        Check("reads your keys or logins", secrets),
        Check(
            "runs code rv cannot see",
            #"\|\s*(?:\S*/)?(?:python[0-9.]*|pypy[0-9.]*|node|ruby|perl|php)\s*-?\s*(?:$|[;&|)])|\(\s*eval\s*\)|,\s*eval\s*\)"#),
        Check(
            "runs a download",
            #"urlretrieve|urlopen|requests\.get|\bfetch\(|\bcurl\b|\bwget\b|https?://"#,
            with: #"os\.chmod|\bchmod\b|0o7[0-7]{2}|\+x\b"#),
        // Shell arithmetic rv cannot work out (`$((n-2))` from a `grep -n`)
        // is no hit of its own: like any text rv cannot read, it runs after
        // a copy (Chris, 21 Dec 2026). What it feeds still has to clear the
        // checks above (`kill -9 $((n-2))`, `rm` of a value).
    ]

    /// What only a remote, a database or git's own store holds: no copy of
    /// the working tree brings it back. Read over `spokenAsShell`, so the
    /// shell and the argument-list spelling are one. The verbs are the
    /// packs' (`cloud.*`, `infrastructure.*`, `kubernetes.*`, `database.*`,
    /// `storage.*`, `platform.*`), which are off by default and which a
    /// program rv cannot read never meets.
    private static let remoteChecks: [Check] = [
        // `rsync --delete` empties a folder, its `.git` included. Written as
        // a list in a program, or fed its folder by `xargs`, too. Beside
        // something that runs it: a script's text a program writes is none.
        Check(
            "deletes files",
            #"\brsync\b(?![^\n;&|]*\s(?:-[A-Za-z]*n[A-Za-z]*|--dry-run|--list-only)(?![\w-]))[^\n;&|]*\s--del(?:ete[\w-]*)?(?![\w-])"#,
            with: #"\bxargs\b|\bparallel\b|\(\s*\)\s*\{|\bfunction\s|subprocess|os\.system|popen|child_process|exec|\bsystem\b|\beval\b|\bsource\s|\$[({\w]"#),
        Check(
            "destroys infrastructure",
            #"\b(?:terraform|tofu|terragrunt|atmos|pulumi|cdk|cdktf|sst|serverless|helmfile|vagrant)\b[^\n;&|]*\b(?:destroy|taint|force-unlock|state\s+(?:rm|mv|delete)|workspace\s+delete|stack\s+rm|(?:apply|up)\b[^\n;&|]*\s(?:--?auto-approve|-y|--yes))\b"#),
        Check(
            "deletes cluster resources",
            #"\bkubectl\b[^\n;&|]*\b(?:delete|drain|replace\b[^\n;&|]*\s--force|scale\b[^\n;&|]*\s--replicas=0)\b|\bhelm\b[^\n;&|]*\b(?:uninstall|delete|rollback)\b"#),
        Check(
            "deletes cloud resources",
            #"\baws\b[^\n;&|]*\s(?:(?:batch-)?delete-\w|terminate-\w|schedule-key-deletion|deregister-\w|purge-\w|s3\s+(?:rb|rm|mv)\b|s3\s+sync\b[^\n;&|]*\s--delete)|\b(?:gcloud|az|gsutil|bq|doctl|flyctl|heroku|vercel|netlify|wrangler|supabase|firebase|hcloud|oci|pscale|neonctl|turso|kamal)\b[^\n;&|]*[\s:](?:delete|destroy|remove|rm|rb|purge|reset|prune)\b|\bgh\s+(?:repo|release|secret|variable|gist|issue|cache|ssh-key|label|run|codespace)\s+(?:delete|remove)\b|\bgh\s+api\b[^\n;&|]*\bDELETE\b"#),
        Check(
            "deletes containers' data",
            #"\b(?:docker|podman)\b[^\n;&|]*\s(?:prune|volume\s+rm|rmi\s|rm\s+[^\n;&|]*-[a-z]*[fv]|down\b[^\n;&|]*\s(?:-v|--volumes))\b"#),
        Check(
            "drops or resets a database",
            #"\bdrop(?:db|user)\s|\bmysqladmin\b[^\n;&|]*\bdrop\b|\bredis-cli\b[^\n;&|]*\b(?i:flushall|flushdb|del|unlink)\b|\bmongorestore\b[^\n;&|]*--drop|\b(?:rails|rake|prisma|sequelize|knex|alembic|diesel|artisan|manage\.py)\b[^\n;&|]*\b(?:db:(?:drop|reset|purge|rollback|migrate:\w+)|migrat(?:e|ion)\s+(?:reset|down|redo)|db\s+push|migrate:(?:fresh|reset|rollback|down)|downgrade|flush|reset_db|database\s+(?:drop|reset))\b"#),
        // SQL counts beside anything that sends it, not in a file's text.
        Check(
            "drops or empties a table",
            #"\b(?i:DROP\s+(?:DATABASE|SCHEMA|TABLE|USER|ROLE|KEYSPACE|VIEW|MATERIALIZED)|TRUNCATE\s+TABLE)\s|\bTRUNCATE\s+\w|(?i:\bDELETE\s+FROM\s+[\w.`]+)\s*(?:;|$)|\b(?i:flushall|flushdb)\b|\bdropDatabase\b|\bdropCollection\b|\bdelete(?:Many|_many)\s*\{\s*\}|\bdrop_(?:all|database|collection|table)\b"#,
            with: #"execut|\.query\b|\.raw\b|\bcursor\b|\bpsql\b|\bmysql\b|\bsqlite3?\b|\bmongo|\bredis|\bpymongo\b|sqlalchemy|\bengine\b|subprocess|child_process"#),
        // A client library's delete call.
        Check(
            "deletes cloud resources",
            #"\bboto3\b|aws-sdk|google\.cloud|@google-cloud|googleapiclient|\bazure\.|\bpymongo\b|\bMongoClient\b|\bredis\b|\bkubernetes\b|\bstripe\b|firebase|supabase|octokit|\bgithub\b"#,
            with: #"\.(?:delete|terminate|purge|destroy|drop|empty|flush)\w*\s|\bDelete\w+Command\b|\bremove_(?:one|all|user|bucket|object)"#),
        Check(
            "sends a delete to a server",
            #"\b(?:requests|httpx|axios|session|client)\.delete\s|\bmethod\s*[:=]\s*DELETE\b|\bcurl\b[^\n;&|]*\s(?:-X|--request)[\s=]*DELETE\b"#),
        // git's own store: stashes, reflog, other worktrees, the remote.
        Check(
            "throws away what git keeps",
            #"\bgit\b[^\n;&|]*\s(?:reset\b[^\n;&|]*\s--(?:hard|merge|keep)|stash\s+(?:drop|clear)|reflog\s+(?:expire|delete)|gc\b[^\n;&|]*\s--prune|update-ref\b[^\n;&|]*\s-d|worktree\s+remove\b[^\n;&|]*\s(?:--force|-f)|branch\b[^\n;&|]*\s-D|clean\b[^\n;&|]*\s-[A-Za-z]*f|push\b[^\n;&|]*\s(?:--force[\w-]*|--mirror|--prune|--delete|-f|-d|[+:]\w\S*))(?=[\s,;&|)}]|$)"#),
    ]
}

extension EngineRegex {
    /// The `', '` between a program's list items.
    static let spokenListComma = EngineRegex(#"\\?["']\s*,\s*\\?["']"#)
    /// A quote, bracket or backslash the shell spelling does not have.
    static let spokenMark = EngineRegex(#"[\\"'\[\]()]"#)
}
