import SwiftUI
import ScreenCommanderCore

/// BetterDisplay-style card: header with connect toggle, sliders, resolution, expandable extras.
struct DisplayCardView: View {
    let snapshot: DisplaySnapshot
    let actions: DisplayActions
    var savedWindowCount = 0

    @State private var brightness: Double = 0
    @State private var volume: Double = 0
    @State private var editingBrightness = false
    @State private var editingVolume = false
    @State private var expanded = false
    @State private var toggleError: String?
    @State private var toggling = false
    @State private var brightnessDebouncer = Debouncer()
    @State private var volumeDebouncer = Debouncer()

    private var display: DisplayInfo { snapshot.display }
    private var ddc: DDCValues? { snapshot.ddc }
    private var isConnected: Bool { display.isEnabled }
    private var busy: Bool { snapshot.isBusy || toggling }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let toggleError {
                errorBanner(toggleError)
            }
            if isConnected {
                controls
            } else {
                Text(disconnectedHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if savedWindowCount > 0 {
                    Label(WindowCountText.saved(savedWindowCount), systemImage: "macwindow.on.rectangle")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .help("Werden nach dem Verbinden zurück auf dieses Display verschoben")
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(isConnected ? 0.07 : 0.03)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
        .onAppear(perform: syncFromModel)
        .onChange(of: ddc?.brightness) { _, _ in if !editingBrightness { syncFromModel() } }
        .onChange(of: ddc?.volume) { _, _ in if !editingVolume { syncFromModel() } }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: isConnected ? "display" : "display.trianglebadge.exclamationmark")
                .font(.title2)
                .foregroundStyle(isConnected ? Color.accentColor : .secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(display.name).font(.headline).lineLimit(1)
                    if display.isMain {
                        Image(systemName: "menubar.rectangle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help("Hauptdisplay")
                    }
                }
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .opacity(isConnected ? 1 : 0.6)
            Spacer()
            if busy {
                ProgressView().controlSize(.small)
            }
            Toggle("", isOn: Binding(get: { isConnected }, set: { _ in runToggle() }))
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(busy)
                .help(isConnected ? "In macOS trennen" : "In macOS verbinden")
        }
    }

    private var subtitle: String {
        guard isConnected else { return "Getrennt" }
        var parts: [String] = []
        if let mode = display.mode { parts.append(mode.label) }
        if let input = ddc?.input { parts.append(InputLabel.text(input)) }
        return parts.isEmpty ? "Verbunden" : parts.joined(separator: " · ")
    }

    private var disconnectedHint: String {
        if let input = ddc?.input {
            return "In macOS getrennt · Monitor-Eingang: \(InputLabel.text(input))"
        }
        return "In macOS getrennt"
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).font(.caption).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                toggleError = nil
            } label: {
                Image(systemName: "xmark").font(.caption2)
            }
            .buttonStyle(.plain)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.15)))
    }

    // MARK: Controls

    @ViewBuilder
    private var controls: some View {
        if let ddc, ddc.isSupported, ddc.brightness != nil {
            sliderRow(icon: "sun.max.fill", value: $brightness, current: ddc.brightness, max: ddc.brightnessMax,
                      editing: $editingBrightness) {
                let v = UInt16(brightness.rounded())
                brightnessDebouncer.schedule { actions.setBrightness(v) }
            }
        }
        if let ddc, ddc.isSupported, ddc.volume != nil {
            sliderRow(icon: "speaker.wave.2.fill", value: $volume, current: ddc.volume, max: ddc.volumeMax,
                      editing: $editingVolume) {
                let v = UInt16(volume.rounded())
                volumeDebouncer.schedule { actions.setVolume(v) }
            }
        }
        if !snapshot.modes.isEmpty {
            modeMenu
        }
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                if ddc?.isSupported == true {
                    inputList
                } else {
                    Text("DDC/CI nicht verfügbar").font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    Task { await actions.setMain() }
                } label: {
                    Label("Als Hauptdisplay setzen", systemImage: "menubar.rectangle")
                }
                .buttonStyle(.borderless)
                .disabled(display.isMain || busy)
            }
            .padding(.top, 6)
        } label: {
            Text("Mehr").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func sliderRow(icon: String, value: Binding<Double>, current: UInt16?, max: UInt16?, editing: Binding<Bool>,
                           onChange: @escaping () -> Void) -> some View {
        let upper = Double(max.flatMap { $0 > 0 ? $0 : nil } ?? 100)
        return HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
            Slider(value: value, in: 0...upper) { isEditing in
                editing.wrappedValue = isEditing
            }
            .controlSize(.small)
            .onChange(of: value.wrappedValue) { _, new in
                // Only user changes differ from the model value; syncs from the model do not write.
                if UInt16(new.rounded()) != current { onChange() }
            }
            Text("\(Int(value.wrappedValue.rounded()))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .trailing)
        }
        .disabled(busy)
    }

    private var modeMenu: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.arrowtriangle.2.outward").foregroundStyle(.secondary).frame(width: 18)
            Menu {
                ForEach(snapshot.modes) { mode in
                    Button {
                        Task { await actions.setMode(mode) }
                    } label: {
                        if mode.modeID == display.mode?.modeID {
                            Label(mode.label, systemImage: "checkmark")
                        } else {
                            Text(mode.label)
                        }
                    }
                }
            } label: {
                Text(display.mode?.label ?? "Auflösung")
            }
            .menuStyle(.borderlessButton)
            .controlSize(.small)
            .disabled(busy)
        }
    }

    private var inputList: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Eingangsquelle").font(.caption).foregroundStyle(.secondary)
            ForEach(snapshot.inputOptions, id: \.self) { value in
                Button {
                    Task { await actions.setInput(value) }
                } label: {
                    HStack {
                        Image(systemName: InputLabel.matches(ddc?.input, value) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(InputLabel.matches(ddc?.input, value) ? Color.accentColor : .secondary)
                        Text(InputLabel.text(value))
                        if InputLabel.matches(snapshot.macInput, value) {
                            Text("Mac")
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(busy)
            }
        }
    }

    // MARK: Actions

    private func runToggle() {
        guard !busy else { return }
        toggling = true
        toggleError = nil
        Task {
            toggleError = await actions.toggle()
            toggling = false
        }
    }

    private func syncFromModel() {
        if let b = ddc?.brightness { brightness = Double(b) }
        if let v = ddc?.volume { volume = Double(v) }
    }
}

#if DEBUG
#Preview("Karten") {
    VStack(spacing: 10) {
        DisplayCardView(snapshot: PreviewData.zowieSnapshot, actions: .noop)
        DisplayCardView(snapshot: PreviewData.dellSnapshot, actions: .noop)
        DisplayCardView(snapshot: PreviewData.zowieOffSnapshot, actions: .noop, savedWindowCount: 7)
    }
    .padding()
    .frame(width: 360)
}
#endif
