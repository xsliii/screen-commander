import SwiftUI
import ScreenCommanderCore

enum SidebarItem: Hashable {
    case display(String)
    case log
}

struct MainWindowView: View {
    static let windowID = "main"

    @Environment(AppState.self) private var appState
    @State private var selection: SidebarItem?

    var body: some View {
        NavigationSplitView {
            SidebarView(snapshots: appState.snapshots, selection: $selection)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            switch selection {
            case .display(let uuid):
                if let display = appState.display(uuid: uuid) {
                    DisplayDetailView(snapshot: appState.snapshot(for: display), actions: appState.actions(for: uuid))
                        .id(uuid)
                } else {
                    ContentUnavailableView("Display nicht verfügbar", systemImage: "display")
                }
            case .log:
                LogView(entries: appState.log, onClear: { appState.clearLog() })
            case nil:
                ContentUnavailableView("Display auswählen", systemImage: "display.2")
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button {
                    Task {
                        await appState.refresh()
                        await appState.refreshAllDDC()
                    }
                } label: {
                    Label("Aktualisieren", systemImage: "arrow.clockwise")
                }
                Button {
                    Task { await appState.reconnectAll() }
                } label: {
                    Label("Alle verbinden", systemImage: "link")
                }
                SettingsLink {
                    Label("Einstellungen", systemImage: "gearshape")
                }
                .help("Einstellungen")
            }
        }
        .frame(minWidth: 720, minHeight: 460)
        .onAppear {
            if selection == nil, let first = appState.displays.first { selection = .display(first.uuid) }
        }
    }
}

struct SidebarView: View {
    let snapshots: [DisplaySnapshot]
    @Binding var selection: SidebarItem?

    var body: some View {
        List(selection: $selection) {
            Section("Displays") {
                ForEach(snapshots) { snap in
                    HStack {
                        Image(systemName: snap.display.isEnabled ? "display" : "display.trianglebadge.exclamationmark")
                            .foregroundStyle(snap.display.isEnabled ? Color.accentColor : .secondary)
                        VStack(alignment: .leading) {
                            Text(snap.display.name)
                            Text(snap.display.isEnabled ? (snap.display.isMain ? "Hauptdisplay" : "Verbunden") : "Getrennt")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .opacity(snap.display.isEnabled ? 1 : 0.6)
                    .tag(SidebarItem.display(snap.id))
                }
            }
            Section("Diagnose") {
                Label("Protokoll", systemImage: "list.bullet.rectangle").tag(SidebarItem.log)
            }
        }
        .listStyle(.sidebar)
    }
}

struct DisplayDetailView: View {
    let snapshot: DisplaySnapshot
    let actions: DisplayActions

    @State private var toggleError: String?
    @State private var working = false

    private var display: DisplayInfo { snapshot.display }
    private var ddc: DDCValues? { snapshot.ddc }

    var body: some View {
        Form {
            Section {
                HStack {
                    Image(systemName: "display").font(.largeTitle).foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading) {
                        Text(display.name).font(.title2.bold())
                        Text(display.isEnabled ? "In macOS verbunden" : "In macOS getrennt")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if snapshot.isBusy || working { ProgressView().controlSize(.small) }
                    Button(display.isEnabled ? "Trennen" : "Verbinden") {
                        working = true
                        toggleError = nil
                        Task {
                            toggleError = await actions.toggle()
                            working = false
                        }
                    }
                    .disabled(snapshot.isBusy || working)
                    Button("Als Hauptdisplay") { Task { await actions.setMain() } }
                        .disabled(!display.isEnabled || display.isMain || snapshot.isBusy)
                }
                if let toggleError {
                    Label(toggleError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }

            Section("Informationen") {
                LabeledContent("Display-ID", value: "\(display.id)")
                LabeledContent("UUID") { Text(display.uuid).textSelection(.enabled).font(.caption.monospaced()) }
                LabeledContent("Hersteller/Modell", value: display.hexIDs)
                LabeledContent("Hauptdisplay", value: display.isMain ? "Ja" : "Nein")
                LabeledContent("Intern", value: display.isBuiltin ? "Ja" : "Nein")
                LabeledContent("Position", value: "x \(Int(display.origin.x)), y \(Int(display.origin.y))")
                LabeledContent("Größe", value: "\(Int(display.bounds.width)) × \(Int(display.bounds.height)) pt")
            }

            Section("Auflösung") {
                if display.isEnabled, !snapshot.modes.isEmpty {
                    Picker("Modus", selection: Binding(
                        get: { display.mode?.modeID ?? -1 },
                        set: { id in
                            guard let mode = snapshot.modes.first(where: { $0.modeID == id }) else { return }
                            Task { await actions.setMode(mode) }
                        }
                    )) {
                        if display.mode == nil { Text("Unbekannt").tag(Int32(-1)) }
                        ForEach(snapshot.modes) { mode in
                            Text(mode.label).tag(mode.modeID)
                        }
                    }
                    .disabled(snapshot.isBusy)
                } else {
                    Text(display.isEnabled ? "Keine Modi verfügbar" : "Nur bei verbundenem Display verfügbar")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                if let ddc, ddc.isSupported {
                    LabeledContent("Eingang", value: inputDescription(ddc))
                    LabeledContent("Helligkeit", value: valueDescription(ddc.brightness, ddc.brightnessMax))
                    LabeledContent("Lautstärke", value: valueDescription(ddc.volume, ddc.volumeMax))
                    if let updated = ddc.lastUpdated {
                        LabeledContent("Gelesen", value: updated.formatted(date: .omitted, time: .standard))
                    }
                    if let err = ddc.lastError {
                        LabeledContent("Fehler") { Text(err).foregroundStyle(.red).textSelection(.enabled) }
                    }
                    Picker("Eingang setzen", selection: Binding(
                        get: { snapshot.inputOptions.first { InputLabel.matches($0, ddc.input) } ?? UInt16.max },
                        set: { value in
                            guard value != .max else { return }
                            Task { await actions.setInput(value) }
                        }
                    )) {
                        if !snapshot.inputOptions.contains(where: { InputLabel.matches($0, ddc.input) }) {
                            Text(InputLabel.text(ddc.input)).tag(UInt16.max)
                        }
                        ForEach(snapshot.inputOptions, id: \.self) { value in
                            Text(InputLabel.matches(value, snapshot.macInput)
                                 ? "\(InputLabel.text(value)) (Mac)" : InputLabel.text(value)).tag(value)
                        }
                    }
                    .disabled(snapshot.isBusy)
                } else {
                    Text(ddc == nil ? "Noch nicht gelesen" : "DDC/CI nicht verfügbar").foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("DDC/CI")
                    Spacer()
                    Button("Neu lesen") { Task { await actions.refreshDDC() } }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(display.name)
    }

    private func inputDescription(_ ddc: DDCValues) -> String {
        guard let input = ddc.input else { return "–" }
        var s = "\(InputLabel.text(input)) (\(String(format: "0x%04X", input)))"
        if InputLabel.matches(input, snapshot.macInput) { s += " · Mac" }
        return s
    }

    private func valueDescription(_ value: UInt16?, _ max: UInt16?) -> String {
        guard let value else { return "–" }
        if let max { return "\(value) / \(max)" }
        return "\(value)"
    }
}

struct LogView: View {
    let entries: [LogEntry]
    let onClear: () -> Void

    var body: some View {
        Table(entries.reversed()) {
            TableColumn("Zeit") { e in
                Text(e.date.formatted(date: .omitted, time: .standard)).font(.caption.monospacedDigit())
            }
            .width(min: 70, ideal: 80, max: 100)
            TableColumn("Stufe") { e in
                Label(levelText(e.level), systemImage: levelIcon(e.level))
                    .foregroundStyle(levelColor(e.level))
                    .font(.caption)
            }
            .width(min: 70, ideal: 90, max: 110)
            TableColumn("Meldung") { e in
                Text(e.message).textSelection(.enabled)
            }
        }
        .navigationTitle("Protokoll")
        .toolbar {
            ToolbarItem {
                Button(action: onClear) { Label("Leeren", systemImage: "trash") }
                    .disabled(entries.isEmpty)
            }
        }
        .overlay {
            if entries.isEmpty { ContentUnavailableView("Keine Einträge", systemImage: "list.bullet.rectangle") }
        }
    }

    private func levelText(_ l: LogEntry.Level) -> String {
        switch l {
        case .info: "Info"
        case .warning: "Warnung"
        case .error: "Fehler"
        }
    }

    private func levelIcon(_ l: LogEntry.Level) -> String {
        switch l {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        }
    }

    private func levelColor(_ l: LogEntry.Level) -> Color {
        switch l {
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        }
    }
}

#if DEBUG
#Preview("Details") {
    DisplayDetailView(snapshot: PreviewData.zowieSnapshot, actions: .noop)
        .frame(width: 560, height: 640)
}

#Preview("Details – getrennt") {
    DisplayDetailView(snapshot: PreviewData.zowieOffSnapshot, actions: .noop)
        .frame(width: 560, height: 500)
}

#Preview("Protokoll") {
    LogView(entries: PreviewData.log, onClear: {})
        .frame(width: 600, height: 300)
}

#Preview("Sidebar") {
    SidebarView(snapshots: [PreviewData.zowieOffSnapshot, PreviewData.dellSnapshot], selection: .constant(nil))
        .frame(width: 230, height: 300)
}
#endif
