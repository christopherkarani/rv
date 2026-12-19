import Foundation
import RVDomain

/// The literal sources of the `ln` commands in `raw` that the command only
/// reads: `ln -s ~/.local/bin/rv-microvm .build/debug/rv-microvm && echo
/// ok` makes a link that points at rv's install and leaves the install as
/// it was.
///
/// A link is a way back to its source, so this holds only when nothing
/// else in the command can reach through it: every `ln` is plain text
/// (bare `-s -n -v -h -L -P` flags, never `-f`, so no existing file is
/// replaced; two or more operands with no quote, `$`, backquote, glob or
/// `..`; the destination absolute or under `~/`), no destination is a
/// source or a folder above one, and the rest of the command has no `$`,
/// backquote, glob, quote, redirect or `cd`, runs only commands that print
/// or read (`linkReadOnlyHeads`), and never names a link's file name or a
/// source's. Empty when any of that fails: every source reads as before.
package func readOnlyLinkSources(_ raw: String) -> Set<String> {
    let segments = splitSegments(raw).map { $0.trimmingCharacters(in: .whitespaces) }
    var links: [(sources: [String], destination: String)] = []
    var rest = ""
    for segment in segments {
        let words = segment.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard words.first == "ln" else {
            rest += segment + "\n"
            continue
        }
        guard let link = plainLink(words) else { return [] }
        links.append(link)
    }
    guard links.isEmpty == false,
          rest.contains(where: { "$`*?[\\'\"<>".contains($0) }) == false,
          // Nothing else may write anywhere a link could stand (`cp -R
          // payload/. .` writes through one it never names): every other
          // command only prints or reads.
          splitSegments(rest).allSatisfy({ segment in
              let head = segment.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).first.map(String.init)
              return head.map(linkReadOnlyHeads.contains) ?? true
          }),
          rest.split(whereSeparator: { $0.isWhitespace || ";&|(){}".contains($0) }).contains("cd") == false
    else { return [] }
    let sources = links.flatMap(\.sources)
    let sourceNames = Set(sources.map(lastName))
    for link in links {
        let destination = trimmedSlashes(link.destination)
        let landingNames = [lastName(destination)] + link.sources.map(lastName)
        if sources.contains(where: { trimmedSlashes($0) == destination || $0.hasPrefix(destination + "/") }) {
            return []
        }
        if landingNames.contains(where: { rest.contains($0) }) { return [] }
    }
    if sourceNames.contains(where: { rest.contains($0) }) { return [] }
    return Set(sources)
}

/// Commands that only print or read, beside a link: none writes a file.
private let linkReadOnlyHeads: Set<String> = [
    "echo", "printf", "ls", "readlink", "file", "stat", "test", "[", "true", "which", "pwd", "wc", "head",
    "tail", "grep", "cat", "diff", "cmp", "shasum", "md5",
]

/// `ln [flags] SOURCE… DEST` with only bare `-s -n -v -h -L -P` flags
/// before two or more plain operands and an absolute destination; nil for
/// anything else.
private func plainLink(_ words: [String]) -> (sources: [String], destination: String)? {
    var operands = Array(words.dropFirst())
    while let flag = operands.first, flag.hasPrefix("-") {
        guard flag.count > 1, flag.dropFirst().allSatisfy({ "snvhLP".contains($0) }) else { return nil }
        operands.removeFirst()
    }
    guard operands.count >= 2,
          operands.allSatisfy({ word in
              word.hasPrefix("-") == false && word.contains(where: { "$`*?[{'\"\\<>".contains($0) }) == false
                  && word.split(separator: "/").contains("..") == false
          }),
          let destination = operands.last, destination.hasPrefix("/") || destination.hasPrefix("~/")
    else { return nil }
    return (Array(operands.dropLast()), operands[operands.count - 1])
}

private func trimmedSlashes(_ path: String) -> String {
    var path = path
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    return path
}

private func lastName(_ path: String) -> String {
    trimmedSlashes(path).split(separator: "/").last.map(String.init) ?? path
}
