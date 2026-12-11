import Foundation
import RVIsolation
import RVTheme

/// The words `rv opencode` adds to the box front door, in one place so
/// they move to `RVTheme.Ink` with the rest. Pure but for reading the
/// project's own OpenCode config.
enum OpenCodeBoxLines {
    /// The project config files that turn rv's plugin off (`-rv` or `-*` in
    /// `plugins`), relative to `project`.
    static func pluginOff(project: String, read: (String) -> Data?) -> [String] {
        BoxOpenCodeHome.projectConfigFiles.filter { relative in
            read("\(project)/\(relative)").map(BoxOpenCodeHome.disablesRV) ?? false
        }
    }

    /// `  rv's plugin is off in this project (opencode.json) · the box still holds`,
    /// grey, or nil when no project config turns it off. Never fails the launch.
    static func pluginOffLine(
        project: String, palette: Palette,
        read: (String) -> Data? = regularFile
    ) -> String? {
        let files = pluginOff(project: project, read: read)
        guard files.isEmpty == false else { return nil }
        let text = "rv's plugin is off in this project (\(files.joined(separator: ", "))) · the box still holds"
        return "  " + (palette.colorsEnabled ? "\(palette.silver)\(text)\(palette.reset)" : text) + "\n"
    }

    /// A regular file's bytes, at most 1 MiB, no link followed: a project
    /// file named `opencode.json` that is a link or a device says nothing.
    static func regularFile(_ path: String) -> Data? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let size = attributes[.size] as? Int, size <= 1 << 20
        else { return nil }
        return FileManager.default.contents(atPath: path)
    }
}
