import CoreGraphics
import Foundation
import ScreenCommanderCore

/// Value snapshot of one display for value-driven views (and previews).
struct DisplaySnapshot: Identifiable, Equatable {
    var display: DisplayInfo
    var ddc: DDCValues?
    var modes: [DisplayMode]
    var inputOptions: [UInt16]
    var macInput: UInt16?
    var isBusy: Bool

    var id: String { display.uuid }
}

/// Actions a display view can trigger. `toggle` returns a user-facing error, nil on success.
struct DisplayActions {
    var toggle: @MainActor () async -> String?
    var setBrightness: @MainActor (UInt16) -> Void
    var setVolume: @MainActor (UInt16) -> Void
    var setInput: @MainActor (UInt16) async -> Void
    var setMode: @MainActor (DisplayMode) async -> Void
    var setMain: @MainActor () async -> Void
    var refreshDDC: @MainActor () async -> Void

    static let noop = DisplayActions(
        toggle: { nil }, setBrightness: { _ in }, setVolume: { _ in }, setInput: { _ in },
        setMode: { _ in }, setMain: {}, refreshDDC: {}
    )
}

/// Debounces rapid calls (slider drags) so only the last value is written.
@MainActor
final class Debouncer {
    private var task: Task<Void, Never>?
    private let delay: Duration

    init(milliseconds: Int = 150) { delay = .milliseconds(milliseconds) }

    func schedule(_ action: @escaping @MainActor () -> Void) {
        task?.cancel()
        let delay = delay
        task = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            action()
        }
    }

    func cancel() { task?.cancel() }
}

enum InputLabel {
    static func matches(_ a: UInt16?, _ b: UInt16?) -> Bool {
        guard let a, let b else { return false }
        return (a & 0xFF) == (b & 0xFF)
    }

    static func text(_ value: UInt16?) -> String {
        guard let value else { return "Unbekannt" }
        return InputSource.label(value)
    }
}

/// Maps known core errors to German UI messages; falls back to the raw text.
enum UIError {
    static func friendly(_ raw: String) -> String {
        if raw.contains("no other display is showing this Mac") {
            return "Trennen verweigert: Kein anderes Display zeigt gerade diesen Mac."
        }
        if raw.contains("last active display") {
            return "Trennen verweigert: Das ist das letzte aktive Display."
        }
        if raw.contains("connectTimeout") || raw.contains("timed out") {
            return "Display ist nach dem Verbinden nicht erschienen (Timeout)."
        }
        return raw
    }
}

extension DisplayInfo {
    var hexIDs: String {
        String(format: "Vendor 0x%04X · Modell 0x%04X · Serial 0x%08X", vendor, model, serial)
    }
}

// MARK: - AppState adapters (UI-side, AppState itself is not modified)

extension AppState {
    func snapshot(for display: DisplayInfo) -> DisplaySnapshot {
        DisplaySnapshot(
            display: display,
            ddc: ddcValues[display.uuid],
            modes: modes[display.uuid] ?? [],
            inputOptions: inputOptions(for: display.uuid),
            macInput: macInput(for: display.uuid),
            isBusy: isBusy(display.uuid)
        )
    }

    var snapshots: [DisplaySnapshot] { displays.map(snapshot(for:)) }

    func actions(for uuid: String) -> DisplayActions {
        DisplayActions(
            toggle: { [weak self] in
                guard let self else { return nil }
                guard !self.isBusy(uuid) else { return nil }
                let wasEnabled = self.display(uuid: uuid)?.isEnabled == true
                let ok = wasEnabled ? await self.disconnect(uuid: uuid) : await self.connect(uuid: uuid)
                return ok ? nil : UIError.friendly(self.lastError ?? "Unbekannter Fehler")
            },
            setBrightness: { [weak self] in self?.setBrightness(uuid: uuid, value: $0) },
            setVolume: { [weak self] in self?.setVolume(uuid: uuid, value: $0) },
            setInput: { [weak self] in await self?.setInput(uuid: uuid, value: $0) },
            setMode: { [weak self] in await self?.setMode(uuid: uuid, mode: $0) },
            setMain: { [weak self] in await self?.makeMain(uuid: uuid) },
            refreshDDC: { [weak self] in await self?.refreshDDC(uuid: uuid) }
        )
    }

    /// Shifts all enabled displays so `uuid` lands at (0,0), which makes it main.
    /// TODO(B1): move into DisplayController so it runs through the operation gate.
    func makeMain(uuid: String) async {
        guard let target = display(uuid: uuid), target.isEnabled, !target.isMain else { return }
        let dx = target.bounds.origin.x
        let dy = target.bounds.origin.y
        let targets = displays.filter(\.isEnabled).map {
            ArrangementTarget(displayID: $0.id, x: Int32($0.bounds.origin.x - dx), y: Int32($0.bounds.origin.y - dy))
        }
        do {
            try await Task.detached { try CGDisplayOriginApplier().apply(targets) }.value
            appendLog("\(target.name) ist jetzt Hauptdisplay")
        } catch {
            lastError = "\(target.name) konnte nicht Hauptdisplay werden: \(error)"
            appendLog(lastError ?? "", level: .error)
        }
        await refresh()
    }

    var isAutomationRunning: Bool {
        if case .running = watcherState { return true }
        return false
    }

    /// Short German description of the watcher phase for badges.
    var watcherPhaseText: String? {
        guard let status = watcherStatus, status.isRunning else { return nil }
        switch status.phase {
        case .idle: return "wartet auf Messwert"
        case .onMac: return "zeigt Mac"
        case .away(let input): return "zeigt \(InputLabel.text(input))"
        case .disconnectedByApp: return "getrennt, wartet auf Rückkehr"
        case .poweredOff: return "ausgeschaltet"
        case .suspended(let until): return "pausiert bis \(until.formatted(date: .omitted, time: .standard))"
        }
    }

    func setAutomation(enabled: Bool) {
        updateSettings { $0.watcher.enabled = enabled }
        if enabled { startAutomation() } else { stopAutomation() }
    }
}
