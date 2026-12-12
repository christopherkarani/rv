import Foundation

/// The one line install.sh adds to the login shell's file so `rv` is on
/// PATH, tagged `# added by rv installer`. Uninstall takes out exactly the
/// lines that end with that tag and nothing else; rv's own fish file goes
/// when nothing else is left in it. A file that is a link, or that cannot
/// be rewritten, is left alone and named.
enum InstallerPathLine {
    static let marker = "# added by rv installer"

    /// Every file install.sh may have written, `~`-relative to `home`.
    static func candidates(home: String, environment: [String: String]) -> [String] {
        let zdot = environment["ZDOTDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? home
        let config = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.config"
        var paths = [zdot + "/.zshrc", home + "/.bashrc", home + "/.bash_profile", fishFile(config: config)]
        if zdot != home { paths.append(home + "/.zshrc") }
        return paths
    }

    static func fishFile(config: String) -> String {
        config + "/fish/conf.d/rv.fish"
    }

    /// The text without rv's tagged lines, or nil when none is there.
    static func stripped(_ text: String) -> String? {
        var lines = text.components(separatedBy: "\n")
        let before = lines.count
        lines.removeAll { $0.trimmingCharacters(in: .whitespaces).hasSuffix(marker) }
        guard lines.count != before else { return nil }
        return lines.joined(separator: "\n")
    }

    static func remove(home: String, environment: [String: String], files: FileOps) -> (removed: [String], kept: [String]) {
        var removed: [String] = []
        var kept: [String] = []
        let fish = fishFile(config: environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.config")
        for path in candidates(home: home, environment: environment) {
            guard let data = files.readData(path), let text = String(data: data, encoding: .utf8),
                  let next = stripped(text)
            else { continue }
            guard files.isSymbolicLink(path) == false else {
                kept.append(path)
                continue
            }
            do {
                if path == fish, next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try files.fileManager.removeItem(atPath: path)
                } else {
                    let mode = (try? files.fileManager.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber
                    try Data(next.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
                    if let mode { try? files.fileManager.setAttributes([.posixPermissions: mode], ofItemAtPath: path) }
                }
                removed.append(path)
            } catch {
                kept.append(path)
            }
        }
        return (removed, kept)
    }
}
