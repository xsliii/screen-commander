import SwiftUI
import ScreenCommanderCore

struct MenuBarContentView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MenuBarLayout(
            snapshots: appState.snapshots,
            profiles: appState.settings.profiles,
            automationState: appState.watcherState,
            runningProfiles: appState.runningProfiles,
            watcherDetail: appState.watcherPhaseText,
            betterDisplayRunning: appState.betterDisplayRunning,
            savedWindowCounts: appState.savedWindowCounts,
            accessibilityMissing: appState.windowRestoreEnabled && !appState.accessibilityTrusted,
            onOpenAccessibility: {
                // Starts polling so the banner disappears once granted, even without app activation.
                appState.requestAccessibility()
                AccessibilitySettings.open()
            },
            actionsFor: { appState.actions(for: $0) },
            onProfile: { id in Task { await appState.runProfile(id: id, direction: .toDevice) } },
            onProfileBack: { id in Task { await appState.runProfile(id: id, direction: .toMac) } },
            onAutomation: { appState.setAutomation(enabled: $0) },
            onReconnectAll: { Task { await appState.reconnectAll() } },
            onOpenWindow: {
                openWindow(id: MainWindowView.windowID)
                NSApp.activate(ignoringOtherApps: true)
            },
            onRefresh: {
                Task {
                    await appState.refresh()
                    await appState.refreshAllDDC()
                }
            }
        )
    }
}

/// Value-driven layout so previews work without a live AppState.
struct MenuBarLayout: View {
    let snapshots: [DisplaySnapshot]
    let profiles: [SwitchProfileConfig]
    let automationState: AutomationState
    var runningProfiles: Set<UUID> = []
    var watcherDetail: String?
    var betterDisplayRunning = false
    var savedWindowCounts: [String: Int] = [:]
    var accessibilityMissing = false
    var onOpenAccessibility: () -> Void = {}
    let actionsFor: (String) -> DisplayActions
    let onProfile: (UUID) -> Void
    let onProfileBack: (UUID) -> Void
    let onAutomation: (Bool) -> Void
    let onReconnectAll: () -> Void
    let onOpenWindow: () -> Void
    let onRefresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            topBar
            if betterDisplayRunning {
                Label("BetterDisplay läuft – DDC-/Display-Zugriffe können sich stören.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if accessibilityMissing {
                AccessibilityMissingBanner(onOpenSettings: onOpenAccessibility)
            }
            profileButtons
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(snapshots) { snap in
                        DisplayCardView(snapshot: snap, actions: actionsFor(snap.id),
                                        savedWindowCount: savedWindowCounts[snap.id] ?? 0)
                    }
                    if snapshots.isEmpty {
                        Text("Keine Displays gefunden").foregroundStyle(.secondary).padding()
                    }
                }
            }
            .frame(maxHeight: 520)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            footer
        }
        .padding(12)
        .frame(width: 360)
    }

    private var topBar: some View {
        HStack {
            Text("Screen Commander").font(.headline)
            Spacer()
            AutomationBadge(state: automationState, detail: watcherDetail, onToggle: onAutomation)
            Button(action: onRefresh) {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Aktualisieren")
        }
    }

    @ViewBuilder
    private var profileButtons: some View {
        if profiles.isEmpty {
            Text("Keine Profile – in den Einstellungen anlegen.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            ForEach(profiles) { profile in
                HStack(spacing: 8) {
                    Button {
                        onProfile(profile.id)
                    } label: {
                        Label(profile.name, systemImage: "arrow.right.circle")
                            .frame(maxWidth: .infinity)
                    }
                    Button {
                        onProfileBack(profile.id)
                    } label: {
                        Label("Zum Mac", systemImage: "desktopcomputer")
                            .frame(maxWidth: .infinity)
                    }
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(runningProfiles.contains(profile.id))
                .help("Profil \(profile.name): Eingang \(InputLabel.text(profile.targetInput))")
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Button(action: onReconnectAll) {
                Label("Alle verbinden", systemImage: "link")
            }
            .help("Alle von dieser App getrennten Displays wieder verbinden")
            Spacer()
            Button(action: onOpenWindow) {
                Image(systemName: "macwindow")
            }
            .help("Hauptfenster öffnen")
            SettingsLink {
                Image(systemName: "gearshape")
            }
            .help("Einstellungen")
            Button {
                NSApp.terminate(nil)
            } label: {
                Image(systemName: "power")
            }
            .help("Beenden")
        }
        .buttonStyle(.borderless)
    }
}

struct AutomationBadge: View {
    let state: AutomationState
    var detail: String?
    let onToggle: (Bool) -> Void

    private var isOn: Bool {
        if case .running = state { return true }
        return false
    }

    private var label: String {
        switch state {
        case .running: "Auto an"
        case .stopped: "Auto aus"
        case .failed: "Auto Fehler"
        }
    }

    private var color: Color {
        switch state {
        case .running: .green
        case .stopped: .secondary
        case .failed: .red
        }
    }

    var body: some View {
        Button {
            onToggle(!isOn)
        } label: {
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(label).font(.caption)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.15)))
        }
        .buttonStyle(.plain)
        .help(helpText)
    }

    private var helpText: String {
        if case .failed(let msg) = state { return "Automatik fehlgeschlagen: \(msg)" }
        if let detail { return "Automatik: \(detail)" }
        return isOn ? "Automatische Input-Erkennung ausschalten" : "Automatische Input-Erkennung einschalten"
    }
}

#if DEBUG
#Preview("Menü") {
    MenuBarLayout(
        snapshots: [PreviewData.zowieSnapshot, PreviewData.dellSnapshot],
        profiles: PreviewData.profiles,
        automationState: .running,
        watcherDetail: "zeigt Mac",
        actionsFor: { _ in .noop },
        onProfile: { _ in }, onProfileBack: { _ in }, onAutomation: { _ in },
        onReconnectAll: {}, onOpenWindow: {}, onRefresh: {}
    )
}

#Preview("Menü – getrennt") {
    MenuBarLayout(
        snapshots: [PreviewData.zowieOffSnapshot, PreviewData.dellSnapshot],
        profiles: [],
        automationState: .failed("DDC nicht erreichbar"),
        betterDisplayRunning: true,
        savedWindowCounts: [PreviewData.zowie.uuid: 7],
        accessibilityMissing: true,
        actionsFor: { _ in .noop },
        onProfile: { _ in }, onProfileBack: { _ in }, onAutomation: { _ in },
        onReconnectAll: {}, onOpenWindow: {}, onRefresh: {}
    )
}
#endif
