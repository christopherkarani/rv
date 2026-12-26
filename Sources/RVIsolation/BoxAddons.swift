import Foundation

/// Which add-on toolchains (``BoxAgentImage/Addon``) a box launch attaches,
/// and the memory that asks for. Swift, for a folder with a
/// `Package.swift` at its top (Chris, 2026-12-21, "all five as shown"). The
/// box's own browser, for every folder: a website may start in an empty one
/// (Chris, 25 Dec 2026: "why does it need package.json?").
/// A folder only a Mac can build never gets here: it goes to the cage.
package enum BoxAddons {
    /// The add-ons with no marker, or one that is in `topLevelNames`, in
    /// manifest order. Pure: ``wanted(project:image:)`` is the file-system adapter.
    package static func wanted(topLevelNames: Set<String>, image: BoxAgentImage = .current) -> [BoxAgentImage.Addon] {
        image.addons.filter { addon in addon.marker.map(topLevelNames.contains) ?? true }
    }

    /// The add-ons `project` asks for: a marker that is a regular file
    /// directly in the folder (a link or a folder by that name does not
    /// count), or none needed. Unreadable means not there. One that every
    /// box has is left out on a `host` nothing is published for, where its
    /// download would fail at each start.
    package static func wanted(
        project: String, image: BoxAgentImage = .current, host: Host = .current
    ) -> [BoxAgentImage.Addon] {
        var names: Set<String> = []
        for marker in image.addons.compactMap(\.marker) {
            var info = stat()
            let path = (project as NSString).appendingPathComponent(marker)
            if lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG { names.insert(marker) }
        }
        return wanted(topLevelNames: names, image: image).filter { addon in
            addon.marker != nil || host == .mac || addon.linux.isEmpty == false
        }
    }

    /// What the box runs on: a Mac takes an add-on's image, Linux its own file.
    package enum Host: Sendable {
        case mac, linux

        #if os(macOS)
        package static let current = Host.mac
        #else
        package static let current = Host.linux
        #endif
    }

    /// The `--addon` values for `addons`; an add-on whose mount or
    /// reference is not acceptable is left out (the box starts without it).
    package static func mounts(_ addons: [BoxAgentImage.Addon]) -> [BoxAddonMount] {
        addons.compactMap { BoxAddonMount(mount: $0.guestMount, image: $0.reference) }
    }

    /// Box memory with `addons` attached: the most any of them needs, and
    /// never less than `base` (nil: the runner's default).
    package static func memoryMiB(base: Int?, addons: [BoxAgentImage.Addon]) -> Int? {
        guard let needed = addons.map(\.memoryMiB).max() else { return base }
        return max(base ?? BoxVMSize.standard.memoryMiB, needed)
    }

    /// The Ready line's word for an attached add-on: `swift 6.4`; the
    /// browser's version tells nobody anything, so it is `browser`.
    package static func readyWord(_ addon: BoxAgentImage.Addon) -> String {
        if addon.name == BoxBrowser.addonName { return addon.name }
        let minor = addon.version.split(separator: ".").prefix(2).joined(separator: ".")
        return "\(addon.name) \(minor)"
    }

    /// The row's word: `Swift`.
    package static func rowLabel(_ addon: BoxAgentImage.Addon) -> String {
        addon.name.prefix(1).uppercased() + addon.name.dropFirst()
    }
}

extension BoxBrowser {
    /// Whether a box for `project` gets the browser.
    static func isWanted(project: String, host: BoxAddons.Host = .current) -> Bool {
        BoxAddons.wanted(project: project, host: host).contains { $0.name == addonName }
    }
}
