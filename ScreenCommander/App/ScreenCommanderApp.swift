import AppKit
import SwiftUI
import ScreenCommanderCore

/// Single AppState instance shared by scenes and the app delegate (AppState starts itself in init).
@MainActor
enum AppStateHolder {
    static let shared = AppState()
}

@main
struct ScreenCommanderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppStateHolder.shared

    var body: some Scene {
        Window("Screen Commander", id: MainWindowView.windowID) {
            MainWindowView()
                .environment(appState)
        }
        MenuBarExtra("Screen Commander", systemImage: "display.2") {
            MenuBarContentView()
                .environment(appState)
        }
        .menuBarExtraStyle(.window)
        Settings {
            SettingsView()
                .environment(appState)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminating = false
    private var replied = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        Task { @MainActor in
            await AppStateHolder.shared.prepareForTermination()
            self.replyTerminate()
        }
        // Never block quitting forever if reconnecting hangs.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(15))
            self.replyTerminate()
        }
        return .terminateLater
    }

    private func replyTerminate() {
        guard !replied else { return }
        replied = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }
}
