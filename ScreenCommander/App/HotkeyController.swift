import KeyboardShortcuts
import ScreenCommanderCore

// Lives in the App target, not in Core: Core is also linked by sccli and the tests and stays free of
// UI packages (KeyboardShortcuts pulls in AppKit/SwiftUI recorder views and a Carbon hotkey center).

extension KeyboardShortcuts.Name {
    /// Toggle the primary profile: on the Mac -> "Zum PC", otherwise -> "Zum Mac".
    static let toggleZowie = Self("toggleZowie")
    /// Primary profile "Zum PC" (target input, then disconnect).
    static let switchToDevice = Self("switchToDevice")
    /// Primary profile back to the Mac (Mac input, connect, confirm input).
    static let switchToMac = Self("switchToMac")
    /// Emergency: connect every display this app disconnected.
    static let reconnectAll = Self("reconnectAll", default: .init(.r, modifiers: [.control, .option, .command]))

    /// All names in display order, with German labels for the settings UI.
    static let screenCommanderAll: [(name: KeyboardShortcuts.Name, label: String)] = [
        (.toggleZowie, "ZOWIE umschalten"),
        (.switchToDevice, "Zum PC"),
        (.switchToMac, "Zum Mac"),
        (.reconnectAll, "Alle Displays verbinden (Notfall)"),
    ]
}

/// Registers global hotkeys and forwards them to `AppState`.
@MainActor
final class HotkeyController {
    private weak var appState: AppState?
    private var registered = false

    init(appState: AppState) {
        self.appState = appState
    }

    func register() {
        guard !registered else { return }
        registered = true
        KeyboardShortcuts.onKeyUp(for: .toggleZowie) { [weak self] in
            self?.run { await $0.togglePrimaryProfile() }
        }
        KeyboardShortcuts.onKeyUp(for: .switchToDevice) { [weak self] in
            self?.run { await $0.runPrimaryProfile(direction: .toDevice) }
        }
        KeyboardShortcuts.onKeyUp(for: .switchToMac) { [weak self] in
            self?.run { await $0.runPrimaryProfile(direction: .toMac) }
        }
        KeyboardShortcuts.onKeyUp(for: .reconnectAll) { [weak self] in
            self?.run {
                $0.appendLog("Hotkey: alle Displays verbinden", level: .warning)
                await $0.reconnectAll()
            }
        }
    }

    private func run(_ body: @escaping @MainActor (AppState) async -> Void) {
        guard let appState else { return }
        Task { @MainActor in await body(appState) }
    }
}
