// rv.app, inside RVApprovals.app: shows rv's pop-ups and banners under rv's
// own name and icon. It holds no key and decides nothing.
//
//   rv-notice ask TITLE BODY NO YES   prints yes, no or none
//   rv-notice notify TEXT             posts one banner
//
// Any other use exits 64. A question that can't be shown exits non-zero, and
// the caller then asks another way.
import AppKit
import Foundation
import UserNotifications

/// Seconds before a question closes unanswered (`MacNotice.giveUpSeconds`),
/// and how long the first banner waits for macOS's own permission question.
let giveUpSeconds: TimeInterval = 120

@MainActor
func ask(title: String, body: String, no: String, yes: String) -> String {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = body
    alert.addButton(withTitle: yes)
    alert.addButton(withTitle: no)
    alert.layout()
    // It can appear while the person is typing somewhere else: no key
    // answers it, so neither button is the blue default.
    for button in alert.buttons { button.keyEquivalent = "" }
    let window = alert.window
    window.level = .modalPanel
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    window.initialFirstResponder = nil
    let giveUp = Timer(timeInterval: giveUpSeconds, repeats: false) { _ in
        MainActor.assumeIsolated { NSApplication.shared.abortModal() }
    }
    RunLoop.main.add(giveUp, forMode: .common)
    window.orderFrontRegardless()
    let response = alert.runModal()
    giveUp.invalidate()
    switch response {
    case .alertFirstButtonReturn: return "yes"
    case .alertSecondButtonReturn: return "no"
    default: return "none"
    }
}

/// Posts `text`; the first time, macOS asks whether rv may send
/// notifications. A no there is final: rv stays quiet.
func notify(_ text: String) async -> Int32 {
    let center = UNUserNotificationCenter.current()
    do {
        guard try await center.requestAuthorization(options: [.alert]) else { return 0 }
        let content = UNMutableNotificationContent()
        content.title = "rv"
        content.body = text
        try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        // The request is handed over asynchronously; leave a moment for it.
        try await Task.sleep(for: .seconds(1))
        return 0
    } catch {
        FileHandle.standardError.write(Data("rv-notice: \(error.localizedDescription)\n".utf8))
        return 1
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "ask" where arguments.count == 5:
    print(ask(title: arguments[1], body: arguments[2], no: arguments[3], yes: arguments[4]))
case "notify" where arguments.count == 2 && Bundle.main.bundleIdentifier != nil:
    let text = arguments[1]
    Task { exit(await notify(text)) }
    dispatchMain()
default:
    FileHandle.standardError.write(Data("usage: rv-notice ask TITLE BODY NO YES | notify TEXT\n".utf8))
    exit(64)
}
