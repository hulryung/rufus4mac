import AppKit
import SwiftUI

@main
struct RufusApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var language = AppLanguage()
    @State private var showingLanguageSettings = false

    var body: some Scene {
        Window("rufus4mac", id: "main") {
            ContentView(showingLanguageSettings: $showingLanguageSettings)
                .environmentObject(language)
                .environment(\.locale, language.locale)
        }
        .defaultSize(width: 660, height: 760)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button(language.text("Language settings…")) { showingLanguageSettings = true }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

/// Keeps the Mac awake and the window open while a USB task runs.
@MainActor
final class TaskGuard {
    static let shared = TaskGuard()
    private var activity: NSObjectProtocol?

    var isBusy: Bool {
        get { activity != nil }
        set {
            guard newValue != isBusy else { return }
            if newValue {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled, .suddenTerminationDisabled,
                              .automaticTerminationDisabled],
                    reason: "A USB task is running")
            } else if let activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
            for window in NSApp.windows { window.standardWindowButton(.closeButton)?.isEnabled = !newValue }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard TaskGuard.shared.isBusy else { return .terminateNow }
        let language = AppLanguage()
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = language.text("A USB task is running")
        alert.informativeText = language.text("If you quit now, the USB will be incomplete. Wait for the task to finish, or cancel it first.")
        alert.addButton(withTitle: language.text("Keep working"))
        alert.addButton(withTitle: language.text("Quit anyway")).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
}
