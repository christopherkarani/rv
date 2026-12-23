import RVDomain

/// A `git` command line, read up to its subcommand.
struct GitCall {
    /// `git` and every word after it, its redirects left out.
    let words: [String]
    /// Where in `words` the subcommand is.
    let verbIndex: Int
    /// The folder it runs in, each `-C` followed.
    var context: FilesystemAnalysisContext
    /// The folder `--work-tree` names, as written.
    let workTree: String?
    /// It names its repository or work tree (`--git-dir`, `--work-tree`),
    /// so neither need be the folder's own.
    let namesRepository: Bool

    /// Nil when the segment runs another program, or git with an option rv
    /// doesn't know or with no subcommand.
    init?(_ segment: FilesystemSegment) {
        guard segment.verb == "git" else { return nil }
        let argv = Argv(program: "git", args: Array(segment.words.dropFirst()))
        words = ["git"] + WriterRedirectFold(argv).stripped.args
        context = segment.context
        var workTree: String?
        var namesRepository = false
        var index = 1
        while index < words.count, words[index].hasPrefix("-") {
            guard let next = consumeGitGlobal(words, at: index) else { return nil }
            let (option, value) = (words[index], words[next - 1])
            if option == "-C" {
                context.workingDirectory = WorkingDirectory(validating: classifyFilesystemTarget(
                    value, context: context).canonical)
            } else if option.hasPrefix("--work-tree") {
                workTree = value == option ? String(option.drop { $0 != "=" }.dropFirst()) : value
            }
            namesRepository = namesRepository || ["--git-dir", "--work-tree"].contains(where: option.hasPrefix)
            index = next
        }
        guard index < words.count else { return nil }
        verbIndex = index
        self.workTree = workTree
        self.namesRepository = namesRepository
    }

    /// The subcommand: `checkout`.
    var verb: String { words[verbIndex].lowercased() }

    /// The words after the subcommand.
    var rest: ArraySlice<String> { words[(verbIndex + 1)...] }
}
