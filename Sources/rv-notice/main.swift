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

/// Shows the question without ever becoming the active app, so what the
/// person is typing elsewhere still goes where it was going. That is why it
/// doesn't use `NSAlert.runModal()`, which activates, and
/// why its policy is `.prohibited`: macOS activates an `.accessory` app as it
/// launches when the app in front started it.
@MainActor
final class Question: NSObject {
    private let alert = NSAlert()

    init(title: String, body: String, no: String, yes: String) {
        super.init()
        alert.messageText = title
        alert.informativeText = body
        connect(alert.addButton(withTitle: yes), to: #selector(answerYes))
        connect(alert.addButton(withTitle: no), to: #selector(answerNo))
    }

    /// Prints the answer and exits; never returns.
    func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        alert.layout()
        // Layout gives the first button Return. No key answers this.
        for button in alert.buttons { button.keyEquivalent = "" }
        let window = alert.window
        window.styleMask.insert(.nonactivatingPanel)
        (window as? NSPanel)?.becomesKeyOnlyIfNeeded = true
        window.level = .modalPanel
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // AppKit would otherwise focus a button, and nil doesn't stick.
        window.initialFirstResponder = window.contentView
        window.center()
        window.orderFrontRegardless()
        perform(#selector(giveUp), with: nil, afterDelay: giveUpSeconds, inModes: [.common])
        app.run()
        exit(1)
    }

    private func connect(_ button: NSButton, to action: Selector) {
        button.target = self
        button.action = action
    }

    @objc private func answerYes() { finish("yes") }
    @objc private func answerNo() { finish("no") }
    @objc private func giveUp() { finish("none") }

    private func finish(_ answer: String) {
        print(answer)
        exit(0)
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
    Question(title: arguments[1], body: arguments[2], no: arguments[3], yes: arguments[4]).run()
case "notify" where arguments.count == 2 && Bundle.main.bundleIdentifier != nil:
    let text = arguments[1]
    Task { exit(await notify(text)) }
    dispatchMain()
default:
    FileHandle.standardError.write(Data("usage: rv-notice ask TITLE BODY NO YES | notify TEXT\n".utf8))
    exit(64)
}
