import Foundation
import RVDomain

/// Imports a program fed to an interpreter on stdin (a quoted heredoc, or a
/// `-c`/`-e` payload reading a pipe) may make and still be judged by the
/// writer scan. The scan models `open(...)` and the guarded `os`/`shutil`
/// calls; a module outside this list can write, fetch or run things the
/// scan does not see (`urllib.request.urlretrieve`, `zipfile.extractall`,
/// `sqlite3.connect`, `logging.FileHandler`), so the program stays limited.

/// Python modules whose writes go through `open`, the guarded `os`/`shutil`
/// attributes, or nowhere.
private let pythonModelledModules: Set<String> = [
    "__future__", "argparse", "base64", "binascii", "bisect", "calendar", "collections", "colorsys",
    "contextlib", "copy", "csv", "dataclasses", "datetime", "decimal", "difflib", "enum", "errno",
    "fnmatch", "fractions", "functools", "glob", "hashlib", "heapq", "hmac", "html", "itertools", "json",
    "keyword", "math", "numbers", "operator", "os", "pathlib", "platform", "plistlib", "pprint",
    "random", "re", "secrets", "shlex", "shutil", "stat", "statistics", "string", "struct", "sys",
    "textwrap", "time", "tomllib", "typing", "unicodedata", "uuid", "zoneinfo",
]

/// Ruby libraries that only parse, format or read.
private let rubyModelledLibraries: Set<String> = [
    "json", "set", "pp", "time", "date", "pathname", "digest", "base64", "securerandom", "shellwords",
]

/// True when every import in `program` names a module the writer scan
/// models. Over-broad on purpose: an import-shaped word in a string literal
/// counts too, and an import rv cannot read whole fails closed.
func interpreterImportsAreModelled(_ program: String, kind: WrapperKind) -> Bool {
    switch kind {
    case .python:
        return pythonImportedModules(program).map { $0.allSatisfy(pythonModelledModules.contains) } ?? false
    case .ruby:
        return rubyRequiredLibraries(program).map { $0.allSatisfy(rubyModelledLibraries.contains) } ?? false
    case .node:
        // Node's loaders are judged by the writer scan (`nodeFsUseIsUnmodeled`).
        return true
    default:
        return false
    }
}

/// Top-level module names of every `import a, b.c as d` and
/// `from x.y import z`. Nil when an import line does not read as plain
/// names (a relative `from . import x`, a continuation, a star), or a
/// pattern here does not compile.
private func pythonImportedModules(_ program: String) -> [String]? {
    var modules: [String] = []
    let statements = program
        .split(whereSeparator: { $0 == "\n" || $0 == ";" })
        .map { $0.trimmingCharacters(in: .whitespaces) }
    for statement in statements where matches(statement, pattern: #"\bimport\b"#) {
        if EngineRegex.pythonFromImport.isMatched(in: statement, whenBroken: false) {
            let words = statement.split(whereSeparator: \.isWhitespace)
            guard words.count >= 2 else { return nil }
            modules.append(topLevel(String(words[1])))
        } else if EngineRegex.pythonPlainImport.isMatched(in: statement, whenBroken: false) {
            let list = statement.dropFirst("import".count)
            for item in list.split(separator: ",") {
                guard let name = item.split(whereSeparator: \.isWhitespace).first else { return nil }
                modules.append(topLevel(String(name)))
            }
        } else {
            return nil
        }
    }
    return modules
}

private func topLevel(_ dotted: String) -> String {
    String(dotted.split(separator: ".").first ?? Substring(dotted))
}

/// Library names of every `require 'x'` / `require "x"`. Nil when a
/// `require` or `load` is not a plain literal.
private func rubyRequiredLibraries(_ program: String) -> [String]? {
    guard matches(program, pattern: #"\b(require_relative|load|autoload)\b"#) == false else { return nil }
    // A broken pattern keeps the text, so its `require` leaves the program limited.
    let residue = EngineRegex.rubyPlainRequire.replacingOrKeeping(in: program, with: " ")
    guard matches(residue, pattern: #"\brequire\b"#) == false else { return nil }
    do {
        return try EngineRegex.rubyPlainRequire.matches(in: program).compactMap { match in
            Range(match.range(at: 2), in: program).map { topLevel(String(program[$0]).replacingOccurrences(of: "/", with: ".")) }
        }
    } catch {
        // swallow: nil keeps the program limited
        return nil
    }
}

extension EngineRegex {
    static let pythonFromImport = EngineRegex(#"^from\s+([A-Za-z_][\w.]*)\s+import\s+[\w\s,()*]+$"#)
    static let pythonPlainImport = EngineRegex(
        #"^import\s+[A-Za-z_][\w.]*(\s+as\s+\w+)?(\s*,\s*[A-Za-z_][\w.]*(\s+as\s+\w+)?)*$"#)
    static let rubyPlainRequire = EngineRegex(#"\brequire\s*\(?\s*(['"])([\w/-]+)\1\s*\)?"#)
}
