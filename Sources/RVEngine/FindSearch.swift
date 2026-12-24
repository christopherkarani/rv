import RVDomain

/// What a `find` looks through and for.
struct FindSearch {
    /// As written; `.` when it names none.
    let folders: [String]
    /// The pattern of its one `-name`. Nil when it may choose otherwise.
    let name: String?
    /// `-delete`, or several `-exec`s one of which deletes or writes over
    /// its file (a single one is read as the command it runs). What is empty
    /// is no loss.
    let deletes: Bool

    static let programs: Set<String> = ["find", "gfind", "bfs"]

    init?(_ whole: String) {
        guard whole.contains("find") || whole.contains("bfs") else { return nil }
        let words = tokenizeFilesystemWords(whole)
        guard let verb = words.firstIndex(where: { Self.programs.contains(basename($0)) }) else { return nil }
        let rest = words[(verb + 1)...].drop { ["-H", "-L", "-P", "-E", "-X", "-x", "-s", "-d"].contains($0) }
        let named = rest.prefix { word in ["-", "(", "!", ")"].contains(where: word.hasPrefix) == false }
        folders = named.isEmpty ? ["."] : Array(named)
        let choice = rest.dropFirst(named.count)
        let names = choice.indices.filter { choice[$0] == "-name" && $0 + 1 < choice.endIndex }
        let mayDiffer = choice.contains { ["-o", "-or", "!", "-not", ","].contains($0) }
        name = names.count == 1 && mayDiffer == false ? choice[names[0] + 1] : nil
        let isEmptyOnly = mayDiffer == false && choice.contains("-empty")
        deletes = isEmptyOnly == false && (choice.contains("-delete") || choice.indices.contains { index in
            choice[index].hasPrefix("-exec") && index + 1 < choice.endIndex && startsLosingVerb(choice[index + 1])
        })
    }

    /// `src/**/*.log` for `src`, when it looks only for `*.log`.
    func narrowed(_ target: FilesystemTarget, in context: FilesystemAnalysisContext) -> FilesystemTarget {
        guard let name, folders.contains(target.apparent) else { return target }
        return classifyFilesystemTarget((target.apparent == "/" ? "" : target.apparent) + "/**/" + name, context: context)
    }
}

extension FilesystemSegment {
    /// The `find` that runs it on what it finds: `find . -exec rm {} +`.
    var runBy: FindSearch? { FindSearch.programs.contains(verb) ? nil : FindSearch(whole) }
}
