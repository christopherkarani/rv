import Foundation

extension String {
    /// The wrappers read `rv observe on` from the passwd home's config.json.
    /// A rendered wrapper under test reads `path` instead, never the real
    /// owner's file, the way rv.c takes `RV_HOOK_OBSERVE_CONFIG_PATH`.
    func pointingObserveConfig(at path: String) -> String {
        replacingOccurrences(of: "_OBSERVE_CONFIG_PATH = None\n", with: "_OBSERVE_CONFIG_PATH = \"\(path)\"\n")
            .replacingOccurrences(
                of: "const RV_OBSERVE_CONFIG_PATH = undefined;",
                with: "const RV_OBSERVE_CONFIG_PATH = \"\(path)\";"
            )
    }

    /// A wrapper under test as a guarding owner has it: no observe config.
    func guardingTestOwner() -> String {
        pointingObserveConfig(at: "/nonexistent/rv-test-owner/.config/rv/config.json")
    }
}
