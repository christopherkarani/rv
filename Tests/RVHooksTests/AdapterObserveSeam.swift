import Foundation

extension String {
    /// The wrappers read `rv observe on` from the passwd home's config.json.
    /// A rendered wrapper under test reads `path` instead, never the real
    /// owner's file, the way rv.c takes `RV_HOOK_OBSERVE_CONFIG_PATH`. Miss
    /// notes go beside it (the Pi package names that folder itself).
    func pointingObserveConfig(at path: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        return replacingOccurrences(of: "_OBSERVE_CONFIG_PATH = None\n", with: "_OBSERVE_CONFIG_PATH = \"\(path)\"\n")
            .replacingOccurrences(
                of: "const RV_OBSERVE_CONFIG_PATH = undefined;",
                with: "const RV_OBSERVE_CONFIG_PATH = \"\(path)\";"
            )
            .replacingOccurrences(
                of: "const RV_MISS_NOTES_DIR = undefined;",
                with: "const RV_MISS_NOTES_DIR = \"\(folder)\";"
            )
    }

    /// A wrapper under test as a guarding owner has it: no observe config.
    func guardingTestOwner() -> String {
        pointingObserveConfig(at: "/nonexistent/rv-test-owner/.config/rv/config.json")
    }
}
