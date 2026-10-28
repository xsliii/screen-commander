import ServiceManagement
import SwiftUI
import ScreenCommanderCore
import KeyboardShortcuts

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsTab()
                .tabItem { Label("Allgemein", systemImage: "gearshape") }
            AutomationSettingsTab()
                .tabItem { Label("Automatik", systemImage: "wand.and.stars") }
            ProfilesSettingsTab()
                .tabItem { Label("Profile", systemImage: "arrow.left.arrow.right") }
            ShortcutsSettingsTab()
                .tabItem { Label("Kurzbefehle", systemImage: "keyboard") }
        }
        .frame(width: 520, height: 520)
    }
}

extension AppState {
    /// Two-way binding into persisted settings.
    func settingsBinding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { self.settings[keyPath: keyPath] },
            set: { value in self.updateSettings { $0[keyPath: keyPath] = value } }
        )
    }

    /// Displays known to the app (live, disconnected) plus UUIDs only present in settings.
    var settingsDisplayChoices: [(uuid: String, name: String)] {
        var result = displays.map { ($0.uuid, $0.name) }
        for uuid in settings.displayPreferences.keys where !result.contains(where: { $0.0 == uuid }) {
            result.append((uuid, uuid == AppSettings.zowieUUID ? "ZOWIE XL LCD" : uuid))
        }
        return result.map { (uuid: $0.0, name: $0.1) }
    }
}

// MARK: - Allgemein

struct GeneralSettingsTab: View {
    @Environment(AppState.self) private var appState
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Bei Anmeldung starten", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in setLaunchAtLogin(enabled) }
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
                if SMAppService.mainApp.status == .requiresApproval {
                    Text("Bitte in den Systemeinstellungen unter Anmeldeobjekte erlauben.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Sicherheit") {
                Toggle("Beim Start alle Displays verbinden", isOn: appState.settingsBinding(\.reconnectAllOnLaunch))
                Toggle("Beim Beenden alle Displays verbinden", isOn: appState.settingsBinding(\.reconnectAllOnQuit))
                Text("Verbindet Displays, die diese App getrennt hat, und stellt den Mac-Eingang wieder ein.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Jetzt alle verbinden") { Task { await appState.reconnectAll() } }
            }
            Section("Fenster") {
                Toggle("Fensterpositionen wiederherstellen", isOn: Binding(
                    get: { appState.windowRestoreEnabled },
                    set: { appState.setWindowRestore(enabled: $0) }
                ))
                LabeledContent("Bedienungshilfen") {
                    if appState.accessibilityTrusted {
                        Label("Erlaubt", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Label("Nicht erlaubt", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
                if !appState.accessibilityTrusted {
                    HStack {
                        Button("Berechtigung anfordern") { appState.requestAccessibility() }
                        Button("Systemeinstellungen öffnen") { AccessibilitySettings.open() }
                    }
                }
                Text("Sichert vor dem Trennen die Fenster auf dem Display und verschiebt sie nach dem Verbinden zurück. Benötigt die Bedienungshilfen-Berechtigung.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        let isEnabled = SMAppService.mainApp.status == .enabled
        guard enabled != isEnabled else { return }
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = "Anmeldeobjekt konnte nicht geändert werden: \(error.localizedDescription)"
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}

// MARK: - Automatik

struct AutomationSettingsTab: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let watcher = appState.settingsBinding(\.watcher)
        Form {
            Section {
                Toggle("Automatische Input-Erkennung", isOn: Binding(
                    get: { appState.settings.watcher.enabled },
                    set: { appState.setAutomation(enabled: $0) }
                ))
                LabeledContent("Status", value: statusText)
                Picker("Überwachtes Display", selection: watcher.displayUUID) {
                    Text("Standard (ZOWIE)").tag(String?.none)
                    ForEach(appState.settingsDisplayChoices, id: \.uuid) { choice in
                        Text(choice.name).tag(Optional(choice.uuid))
                    }
                }
            }
            Section("Abfrage") {
                LabeledContent("Intervall") {
                    Stepper(value: watcher.interval, in: 0.5...10, step: 0.5) {
                        Text(String(format: "%.1f s", appState.settings.watcher.interval)).monospacedDigit()
                    }
                }
                LabeledContent("Entprellen") {
                    Stepper(value: watcher.debounceCount, in: 1...10) {
                        Text("\(appState.settings.watcher.debounceCount) gleiche Werte").monospacedDigit()
                    }
                }
                Toggle("Trennen, wenn Monitor den Mac-Eingang verlässt", isOn: watcher.autoDisconnect)
                Toggle("Verbinden, wenn Monitor zum Mac-Eingang zurückkehrt", isOn: watcher.autoReconnect)
            }
            Section("Mac-Eingang pro Display") {
                ForEach(appState.settingsDisplayChoices, id: \.uuid) { choice in
                    Picker(choice.name, selection: macInputBinding(choice.uuid)) {
                        Text("Unbekannt").tag(UInt16?.none)
                        ForEach(appState.inputOptions(for: choice.uuid), id: \.self) { value in
                            Text(InputLabel.text(value)).tag(Optional(value))
                        }
                    }
                }
                Text("Wenn der Monitor einen anderen Eingang zeigt, gilt das Display als nicht sichtbar.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var statusText: String {
        switch appState.watcherState {
        case .running: "Läuft"
        case .stopped: "Gestoppt"
        case .failed(let msg): "Fehler: \(msg)"
        }
    }

    private func macInputBinding(_ uuid: String) -> Binding<UInt16?> {
        Binding(
            get: { appState.macInput(for: uuid) },
            set: { value in
                appState.updateSettings { s in
                    var prefs = s.displayPreferences[uuid] ?? DisplayPreferences()
                    prefs.macInput = value
                    s.displayPreferences[uuid] = prefs
                }
            }
        )
    }
}

// MARK: - Profile

struct ProfilesSettingsTab: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Form {
            Section {
                if appState.settings.profiles.isEmpty {
                    Text("Noch keine Profile.").foregroundStyle(.secondary)
                }
                ForEach(appState.settings.profiles) { profile in
                    ProfileEditor(profile: profileBinding(profile.id), displays: appState.settingsDisplayChoices,
                                  inputOptions: appState.inputOptions(for: profile.displayUUID)) {
                        appState.updateSettings { $0.profiles.removeAll { $0.id == profile.id } }
                    }
                }
            } footer: {
                Text("Ein Profil stellt den Eingang um und trennt das Display in macOS. „Zum Mac“ verbindet es wieder und wählt den Mac-Eingang.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Button("Profil hinzufügen", systemImage: "plus") {
                    let uuid = appState.settingsDisplayChoices.first?.uuid ?? AppSettings.zowieUUID
                    appState.updateSettings {
                        $0.profiles.append(SwitchProfileConfig(name: "Zum PC", displayUUID: uuid,
                                                               targetInput: InputSource.hdmi1.rawValue))
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func profileBinding(_ id: UUID) -> Binding<SwitchProfileConfig> {
        Binding(
            get: {
                appState.settings.profiles.first { $0.id == id }
                    ?? SwitchProfileConfig(id: id, name: "", displayUUID: "", targetInput: 0)
            },
            set: { value in
                appState.updateSettings { s in
                    if let i = s.profiles.firstIndex(where: { $0.id == id }) { s.profiles[i] = value }
                }
            }
        )
    }
}

struct ProfileEditor: View {
    @Binding var profile: SwitchProfileConfig
    let displays: [(uuid: String, name: String)]
    let inputOptions: [UInt16]
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Name", text: $profile.name)
                Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
            }
            Picker("Display", selection: $profile.displayUUID) {
                if !displays.contains(where: { $0.uuid == profile.displayUUID }) {
                    Text(profile.displayUUID.isEmpty ? "–" : profile.displayUUID).tag(profile.displayUUID)
                }
                ForEach(displays, id: \.uuid) { Text($0.name).tag($0.uuid) }
            }
            Picker("Ziel-Eingang", selection: $profile.targetInput) {
                if !inputOptions.contains(profile.targetInput) {
                    Text(InputLabel.text(profile.targetInput)).tag(profile.targetInput)
                }
                ForEach(inputOptions, id: \.self) { Text(InputLabel.text($0)).tag($0) }
            }
            Toggle("Display in macOS trennen", isOn: $profile.disconnectDisplay)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Kurzbefehle

struct ShortcutsSettingsTab: View {
    @Environment(AppState.self) private var appState

    private var primaryText: String {
        appState.primaryProfile.map { ": \($0.name)" } ?? " – kein Profil angelegt"
    }

    var body: some View {
        Form {
            Section {
                ForEach(KeyboardShortcuts.Name.screenCommanderAll, id: \.name) { item in
                    KeyboardShortcuts.Recorder(item.label, name: item.name)
                }
            } footer: {
                Text("„Zum PC“/„Zum Mac“ gelten für das primäre Profil (ZOWIE)\(primaryText).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

#if DEBUG
#Preview("Profil") {
    ProfileEditor(profile: .constant(PreviewData.profiles[0]),
                  displays: [(PreviewData.zowie.uuid, PreviewData.zowie.name), (PreviewData.dell.uuid, PreviewData.dell.name)],
                  inputOptions: [0x0F, 0x03, 0x11, 0x12], onDelete: {})
        .padding()
        .frame(width: 420)
}
#endif
