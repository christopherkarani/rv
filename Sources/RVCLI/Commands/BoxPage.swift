import Foundation
import RVDomain
import RVIsolation

/// A box port the person said yes to, shown in their browser. `rv` does this
/// on Linux: it alone runs with their desktop session, and a browser started
/// by the box's own processes would end with the box.
enum BoxPage {
    /// Whether this launch asks at its terminal before a box port opens.
    static func asks(_ launch: MicroVMLaunchOptions?, atTerminal: Bool) -> Bool {
        #if os(Linux)
        launch?.guest == .linux && atTerminal && LinuxBoxSupport.isOpen(.devServers)
        #else
        false
        #endif
    }

    static func open(
        port: Int, environment: [String: String] = ProcessInfo.processInfo.environment,
        opener: @escaping @Sendable (URL) -> Void = { _ = ConnectFlow.openInBrowser($0) }
    ) {
        guard let page = page(port: port, environment: environment) else { return }
        // Some desktops' opener stays for as long as the browser does.
        Thread.detachNewThread { opener(page) }
    }

    /// Nil without a desktop: the opener would start a text browser on this
    /// terminal. The line that says the port is open has the address.
    static func page(port: Int, environment: [String: String]) -> URL? {
        let desktops = [environment["WAYLAND_DISPLAY"], environment["DISPLAY"]]
        guard desktops.contains(where: { ($0 ?? "").isEmpty == false }) else { return nil }
        return URL(string: BoxPortForward.url(port: port))
    }
}
