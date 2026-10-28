import AppKit
import CoreGraphics
import Foundation
import Observation
import os
import ScreenCommanderCore

/// Last known DDC values of one display (nil = not read / unsupported).
struct DDCValues: Equatable, Sendable {
    var input: UInt16?
    var inputMax: UInt16?
    var brightness: UInt16?
    var brightnessMax: UInt16?
    var volume: UInt16?
    var volumeMax: UInt16?
    /// A DDC proxy was found for the display.
    var isSupported = false
    var lastUpdated: Date?
    var lastError: String?
}

struct LogEntry: Identifiable, Sendable, Equatable {
    enum Level: String, Sendable { case info, warning, error }
    let id = UUID()
    let date: Date
    let level: Level
    let message: String
}

// B2: coarse watcher state; details in `AppState.watcherStatus`.
enum AutomationState: Equatable, Sendable {
    case stopped
    case running
    case failed(String)
}

@MainActor
@Observable
final class AppState {
    // MARK: Observable state

    /// Live displays plus displays disconnected by this app (isEnabled = false).
    private(set) var displays: [DisplayInfo] = []
    /// Keyed by display UUID.
    private(set) var ddcValues: [String: DDCValues] = [:]
    /// Available modes per display UUID (enabled displays only).
    private(set) var modes: [String: [DisplayMode]] = [:]
    /// UUIDs with an operation in progress.
    private(set) var busy: Set<String> = []
    private(set) var settings: AppSettings
    var lastError: String?
    private(set) var log: [LogEntry] = []

    // B2: automation state
    var watcherState: AutomationState = .stopped
    /// B2: live watcher details (phase, last input); nil while stopped.
    private(set) var watcherStatus: InputWatcherStatus?
    /// B2: BetterDisplay is running (competing DDC/config access).
    private(set) var betterDisplayRunning = false
    /// B2: profile IDs currently running.
    private(set) var runningProfiles: Set<UUID> = []

    // Window restore
    /// Accessibility permission; re-checked on app activation and before capture/restore.
    private(set) var accessibilityTrusted = AccessibilityPermission.isTrusted
    /// Saved windows per display UUID (disconnected displays only).
    private(set) var savedWindowCounts: [String: Int] = [:]
    var windowRestoreEnabled: Bool { settings.restoreWindows }

    // MARK: Services

    let settingsStore: SettingsStoring
    let ddc: DDCService
    let controller: DisplayController

    @ObservationIgnored private var observer: DisplayReconfigurationObserver?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var pendingWrites: [WriteKey: UInt16] = [:]
    @ObservationIgnored private var writers: Set<WriteKey> = []
    @ObservationIgnored private var started = false
    // B2
    @ObservationIgnored private var watcher: InputWatcher?
    /// Incremented per watcher; callbacks of replaced watchers are ignored.
    @ObservationIgnored private var watcherGeneration = 0
    /// Chain of pending `InputWatcher.stop()` calls (awaited before quitting).
    @ObservationIgnored private var watcherStops: Task<Void, Never>?
    @ObservationIgnored private var emergencyReconnectRunning = false
    @ObservationIgnored private var activeWatcherKey: WatcherKey?
    @ObservationIgnored private var hotkeys: HotkeyController?
    @ObservationIgnored private var automationInFlight: Set<String> = []
    @ObservationIgnored private var terminationPrepared = false
    /// Set on screensDidSleep; cleared `wakeGrace` after screensDidWake. The watcher pauses meanwhile,
    /// because without a DP signal the XL2750 hunts to another input on its own.
    @ObservationIgnored private var screensAsleep = false
    @ObservationIgnored private var wakeTask: Task<Void, Never>?
    static let wakeGrace: TimeInterval = 10
    @ObservationIgnored private var notificationTokens: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private let windowManager = WindowLayoutManager()
    @ObservationIgnored private var windowLayouts = WindowLayoutStore()
    @ObservationIgnored private var windowRestoreTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var accessibilityWarned = false
    @ObservationIgnored private var accessibilityPoll: Task<Void, Never>?

    private struct WatcherKey: Equatable { let config: WatcherConfig; let uuid: String; let macInput: UInt16 }

    private struct WriteKey: Hashable { let uuid: String; let vcp: UInt8 }

    static let maxLogEntries = 500

    init(settingsStore: SettingsStoring = AppSettingsStore(), ddc: DDCService = DDCService()) {
        self.settingsStore = settingsStore
        self.ddc = ddc
        self.settings = settingsStore.load()
        self.controller = DisplayController(settings: settingsStore, ddc: ddc)
        start()
    }

    /// Idempotent: registers the reconfiguration callback, loads displays, reconnects on launch if enabled.
    func start() {
        guard !started else { return }
        started = true
        observer = DisplayReconfigurationObserver { _, flags in
            guard !flags.contains(.beginConfigurationFlag) else { return }
            Task { @MainActor [weak self] in
                self?.ddc.invalidateMisses()
                self?.scheduleRefresh(emergencyCheck: true)
            }
        }
        Task { await launchSequence() }  // B2
    }

    /// Call from `applicationShouldTerminate` (reply `.terminateLater`, then reply after this returns).
    func prepareForTermination() async {
        terminationPrepared = true  // B2
        stopAutomation()
        // An in-flight watcher action must not run after the reconnect below.
        await watcherStops?.value
        let deadline = Date().addingTimeInterval(5)
        while !automationInFlight.isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if settings.reconnectAllOnQuit, !settingsStore.load().disconnectedDisplays.isEmpty {
            await reconnectAll()
        }
        for entry in windowRestoreTasks.values { await entry.task.value }
    }

    // MARK: Queries

    func display(uuid: String) -> DisplayInfo? { displays.first { $0.uuid == uuid } }
    func macInput(for uuid: String) -> UInt16? { settings.macInput(for: uuid) }
    func inputOptions(for uuid: String) -> [UInt16] { settings.inputOptions(for: uuid) }
    func isBusy(_ uuid: String) -> Bool { busy.contains(uuid) }
    var enabledDisplayCount: Int { displays.filter(\.isEnabled).count }

    // MARK: Refresh

    func scheduleRefresh(after delay: TimeInterval = 0.3, emergencyCheck: Bool = false) {
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await refresh()
            if emergencyCheck { await reconnectIfNoDisplayLeft() }
        }
    }

    /// Emergency rule: no enabled display left (e.g. DELL unplugged while the ZOWIE is disconnected) -> reconnect all.
    private func reconnectIfNoDisplayLeft() async {
        guard !emergencyReconnectRunning, !terminationPrepared, enabledDisplayCount == 0,
              !settingsStore.load().disconnectedDisplays.isEmpty else { return }
        // Reconfiguration can be transient (sleep/wake); confirm before acting.
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        await refresh()
        guard !emergencyReconnectRunning, enabledDisplayCount == 0,
              !settingsStore.load().disconnectedDisplays.isEmpty else { return }
        emergencyReconnectRunning = true
        defer { emergencyReconnectRunning = false }
        appendLog("Kein aktives Display mehr – getrennte Displays werden verbunden", level: .warning)
        await reconnectAll()
    }

    func refresh() async {
        let list = await controller.displays()
        displays = list
        settings = settingsStore.load()
        updateSavedWindowCounts()
        let controller = controller
        let enabled = list.filter(\.isEnabled).map { ($0.uuid, $0.id) }
        modes = await Task.detached {
            Dictionary(enabled.map { ($0.0, controller.availableModes(for: $0.1)) }, uniquingKeysWith: { a, _ in a })
        }.value
    }

    /// Reads input, brightness and volume (also works for disconnected displays while the DDC proxy exists).
    func refreshDDC(uuid: String) async {
        guard let display = display(uuid: uuid) else { return }
        let ddc = ddc
        let id = display.id
        var result = await Task.detached { () -> DDCValues in
            var v = DDCValues()
            v.isSupported = ddc.entry(for: id) != nil
            guard v.isSupported else { return v }
            var errors: [String] = []
            func read(_ code: VCPCode) -> (UInt16, UInt16)? {
                do { return try ddc.read(vcp: code.rawValue, for: id) } catch {
                    errors.append("\(code.name): \(error)")
                    return nil
                }
            }
            if let r = read(.inputSource) { (v.input, v.inputMax) = r }
            if let r = read(.brightness) { (v.brightness, v.brightnessMax) = r }
            if let r = read(.volume) { (v.volume, v.volumeMax) = r }
            v.lastUpdated = Date()
            v.lastError = errors.isEmpty ? nil : errors.joined(separator: "; ")
            return v
        }.value
        // Pending/in-flight slider writes are newer than this read.
        let old = ddcValues[uuid]
        for (vcp, path) in [(VCPCode.brightness, \DDCValues.brightness), (VCPCode.volume, \DDCValues.volume)] {
            let key = WriteKey(uuid: uuid, vcp: vcp.rawValue)
            if pendingWrites[key] != nil || writers.contains(key), let old { result[keyPath: path] = old[keyPath: path] }
        }
        ddcValues[uuid] = result
    }

    func refreshAllDDC() async {
        for d in displays { await refreshDDC(uuid: d.uuid) }
    }

    // MARK: Connect / disconnect

    @discardableResult
    func disconnect(uuid: String, origin: DisconnectOrigin = .manual) async -> Bool {
        let name = display(uuid: uuid)?.name ?? uuid
        guard begin(uuid) else { return false }
        defer { end(uuid) }
        cancelWindowRestore(uuid)
        let windows = await captureWindows(uuid)
        do {
            try await controller.disconnect(uuid: uuid, origin: origin)
            appendLog("\(name) getrennt")
            if let windows {
                storeWindows(windows, name: name)
            } else {
                windowLayouts.discard(uuid)  // never restore an older snapshot
                updateSavedWindowCounts()
            }
            await refresh()
            return true
        } catch {
            fail("\(name) konnte nicht getrennt werden: \(error)")
            await refresh()
            return false
        }
    }

    @discardableResult
    func connect(uuid: String, switchToMacInput: Bool = true) async -> Bool {
        let name = display(uuid: uuid)?.name ?? uuid
        guard begin(uuid) else { return false }
        defer { end(uuid) }
        let persistedWindows = settingsStore.load().disconnectedDisplays[uuid]?.windowLayout
        do {
            let report = try await controller.connect(uuid: uuid, switchToMacInput: switchToMacInput)
            logConnect(name: name, report)
            await refresh()
            scheduleWindowRestore(uuid, persisted: persistedWindows)
            await refreshDDC(uuid: uuid)
            return true
        } catch {
            fail("\(name) konnte nicht verbunden werden: \(error)")
            await refresh()
            return false
        }
    }

    func toggle(uuid: String) async {
        if display(uuid: uuid)?.isEnabled == true {
            await disconnect(uuid: uuid)
        } else {
            await connect(uuid: uuid)
        }
    }

    /// Emergency / quit: connect every display this app disconnected.
    @discardableResult
    func reconnectAll(switchToMacInput: Bool = true) async -> Bool {
        noteManualAction(nil)  // B2
        let records = settingsStore.load().disconnectedDisplays
        let results = await controller.reconnectAll(switchToMacInput: switchToMacInput)
        var ok = true
        var connected: [String] = []
        for (uuid, result) in results {
            let name = display(uuid: uuid)?.name ?? uuid
            switch result {
            case .success(let report):
                logConnect(name: name, report)
                connected.append(uuid)
            case .failure(let error):
                ok = false
                fail("\(name) konnte nicht verbunden werden: \(error)")
            }
        }
        if results.isEmpty { appendLog("Keine getrennten Displays") }
        await refresh()
        for uuid in connected { scheduleWindowRestore(uuid, persisted: records[uuid]?.windowLayout) }
        return ok
    }

    // MARK: DDC controls

    /// Coalesced: safe to call from a slider on every change.
    func setBrightness(uuid: String, value: UInt16) {
        let v = VCPCode.brightness.clamp(value, max: ddcValues[uuid]?.brightnessMax)
        ddcValues[uuid, default: DDCValues()].brightness = v
        enqueueWrite(uuid: uuid, vcp: .brightness, value: v)
    }

    /// Coalesced: safe to call from a slider on every change.
    func setVolume(uuid: String, value: UInt16) {
        let v = VCPCode.volume.clamp(value, max: ddcValues[uuid]?.volumeMax)
        ddcValues[uuid, default: DDCValues()].volume = v
        enqueueWrite(uuid: uuid, vcp: .volume, value: v)
    }

    /// Writes VCP 0x60 unclamped (reported max is unreliable). Does not connect/disconnect.
    @discardableResult
    func setInput(uuid: String, value: UInt16) async -> Bool {
        guard let display = display(uuid: uuid) else { return false }
        noteManualAction(uuid)  // B2
        let ddc = ddc
        let id = display.id
        // Safety rule: a connected display may leave the Mac input only if another display shows the Mac.
        let mac = macInput(for: uuid)
        if display.isEnabled, mac.map({ $0 & 0xFF != value & 0xFF }) ?? true {
            do {
                try await validateDisconnect(uuid)
            } catch {
                fail("\(display.name): Eingang nicht umgeschaltet – kein anderes Display zeigt den Mac (\(error))")
                return false
            }
        }
        do {
            try await Task.detached { try ddc.write(vcp: VCPCode.inputSource.rawValue, value: value, for: id) }.value
            ddcValues[uuid, default: DDCValues()].input = value
            appendLog("\(display.name): Eingang → \(InputSource.label(value))")
            return true
        } catch {
            fail("\(display.name): Eingang konnte nicht gesetzt werden: \(error)")
            return false
        }
    }

    @discardableResult
    func setMode(uuid: String, mode: DisplayMode) async -> Bool {
        let name = display(uuid: uuid)?.name ?? uuid
        do {
            try await controller.setMode(mode, uuid: uuid)
            appendLog("\(name): Auflösung \(mode.label)")
            await refresh()
            return true
        } catch {
            fail("\(name): Auflösung konnte nicht gesetzt werden: \(error)")
            return false
        }
    }

    // MARK: Settings

    func updateSettings(_ body: (inout AppSettings) -> Void) {
        settings = settingsStore.update(body)
        automationSettingsChanged()  // B2
    }

    // MARK: Window restore

    func setWindowRestore(enabled: Bool) {
        updateSettings { $0.restoreWindows = enabled }
        appendLog(enabled ? "Fensterpositionen werden wiederhergestellt" : "Fensterpositionen werden nicht wiederhergestellt")
        if enabled { _ = checkAccessibility() }
    }

    /// Shows the system prompt and polls (max. 60 s) until the permission is granted.
    func requestAccessibility() {
        accessibilityTrusted = AccessibilityPermission.request()
        accessibilityPoll?.cancel()
        guard !accessibilityTrusted else { return }
        accessibilityPoll = Task { [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                if self.refreshAccessibility() { return }
            }
        }
    }

    @discardableResult
    private func refreshAccessibility() -> Bool {
        let trusted = AccessibilityPermission.isTrusted
        if trusted != accessibilityTrusted {
            accessibilityTrusted = trusted
            if trusted { appendLog("Bedienungshilfen-Berechtigung erteilt") }
        }
        if trusted { accessibilityWarned = false }
        return trusted
    }

    /// Re-checks the permission; logs one warning while it is missing.
    private func checkAccessibility() -> Bool {
        guard !refreshAccessibility() else { return true }
        if !accessibilityWarned {
            accessibilityWarned = true
            appendLog("Fensterpositionen: Bedienungshilfen-Berechtigung fehlt (Systemeinstellungen > Datenschutz & Sicherheit > Bedienungshilfen)",
                      level: .warning)
        }
        return false
    }

    /// Windows on the display right before a disconnect; nil if disabled, not permitted or nothing to save.
    private func captureWindows(_ uuid: String) async -> WindowLayoutSnapshot? {
        guard settings.restoreWindows, checkAccessibility() else { return nil }
        let enabled = await controller.displays().filter(\.isEnabled)
        guard let target = enabled.first(where: { $0.uuid == uuid }) else { return nil }
        let manager = windowManager
        let all = enabled.map(\.bounds)
        let snapshot = await Task.detached {
            manager.capture(displayUUID: uuid, bounds: target.bounds, allBounds: all)
        }.value
        return snapshot.windows.isEmpty ? nil : snapshot
    }

    /// In memory for this session, persisted in the disconnect record for a relaunch.
    private func storeWindows(_ snapshot: WindowLayoutSnapshot, name: String) {
        windowLayouts.save(snapshot)
        settingsStore.update { $0.disconnectedDisplays[snapshot.displayUUID]?.windowLayout = snapshot }
        appendLog("\(name): \(snapshot.windows.count) Fenster gesichert")
        updateSavedWindowCounts()
    }

    /// Consumes the display's snapshot and moves its windows back (background task, logged when done).
    private func scheduleWindowRestore(_ uuid: String, persisted: WindowLayoutSnapshot?) {
        let snapshot = windowLayouts.take(uuid, persisted: persisted)
        updateSavedWindowCounts()
        guard let snapshot, settings.restoreWindows, let target = display(uuid: uuid), target.isEnabled,
              checkAccessibility() else { return }
        cancelWindowRestore(uuid)
        let manager = windowManager
        let token = UUID()
        let task = Task { [weak self] in
            let report = await manager.restore(snapshot, targetBounds: target.bounds)
            guard let self else { return }
            if self.windowRestoreTasks[uuid]?.token == token { self.windowRestoreTasks[uuid] = nil }
            guard !Task.isCancelled else { return }
            self.logWindowRestore(name: target.name, report)
        }
        windowRestoreTasks[uuid] = (token, task)
    }

    private func cancelWindowRestore(_ uuid: String) {
        windowRestoreTasks.removeValue(forKey: uuid)?.task.cancel()
    }

    private func logWindowRestore(name: String, _ report: WindowRestoreReport) {
        var message = "\(name): Fenster wiederhergestellt: \(report.moved) von \(report.total)"
        var details: [String] = []
        if report.missing > 0 { details.append("\(report.missing) nicht gefunden") }
        if report.failed > 0 { details.append("\(report.failed) nicht verschiebbar") }
        if !details.isEmpty { message += " (\(details.joined(separator: ", ")))" }
        appendLog(message, level: report.failed > 0 ? .warning : .info)
    }

    /// In-memory snapshot, else the persisted one, for every display this app disconnected.
    private func updateSavedWindowCounts() {
        let memory = windowLayouts.counts
        var counts: [String: Int] = [:]
        for (uuid, record) in settings.disconnectedDisplays {
            if let n = memory[uuid] ?? record.windowLayout?.windows.count, n > 0 { counts[uuid] = n }
        }
        if counts != savedWindowCounts { savedWindowCounts = counts }
    }

    // MARK: Log

    private static let logger = Logger(subsystem: "de.coding9.screencommander", category: "app")

    func appendLog(_ message: String, level: LogEntry.Level = .info) {
        switch level {
        case .info: Self.logger.info("\(message, privacy: .public)")
        case .warning: Self.logger.warning("\(message, privacy: .public)")
        case .error: Self.logger.error("\(message, privacy: .public)")
        }
        log.append(LogEntry(date: Date(), level: level, message: message))
        if log.count > Self.maxLogEntries { log.removeFirst(log.count - Self.maxLogEntries) }
    }

    func clearLog() { log.removeAll() }

    // MARK: Automation (B2)

    nonisolated static let betterDisplayBundleID = "pro.betterdisplay.BetterDisplay"

    /// First profile for the ZOWIE, else the first profile.
    var primaryProfile: SwitchProfileConfig? {
        settings.profiles.first { $0.displayUUID == AppSettings.zowieUUID } ?? settings.profiles.first
    }

    /// Starts (or restarts) the InputWatcher according to `settings.watcher`; stops it if disabled.
    func startAutomation() {
        let s = settings
        guard s.watcher.enabled else {
            stopAutomation()
            return
        }
        let uuid = s.watchedDisplayUUID
        guard let mac = s.macInput(for: uuid) else {
            stopWatcher()
            watcherState = .failed("Kein Mac-Eingang für das überwachte Display konfiguriert")
            return
        }
        let key = WatcherKey(config: s.watcher, uuid: uuid, macInput: mac)
        if watcher != nil, activeWatcherKey == key { return }
        stopWatcher()
        let w = InputWatcher(uuid: uuid, policy: InputWatcherPolicy(config: s.watcher, macInput: mac),
                             interval: s.watcher.interval, environment: makeWatcherEnvironment(generation: watcherGeneration))
        watcher = w
        activeWatcherKey = key
        watcherState = .running
        appendLog("Automatik gestartet (\(display(uuid: uuid)?.name ?? uuid))")
        Task { await w.start() }
    }

    func stopAutomation() {
        let wasRunning = watcher != nil
        stopWatcher()
        watcherState = .stopped
        if wasRunning { appendLog("Automatik gestoppt") }
    }

    /// Toggles the profile: display on the Mac -> "Zum Gerät", otherwise -> "Zum Mac".
    func runProfile(id: UUID) async {
        guard let profile = settings.profiles.first(where: { $0.id == id }) else {
            fail("Profil nicht gefunden")
            return
        }
        await runProfile(id: id, direction: suggestedDirection(for: profile))
    }

    @discardableResult
    func runProfile(id: UUID, direction: SwitchDirection) async -> Bool {
        guard let profile = settings.profiles.first(where: { $0.id == id }) else {
            fail("Profil nicht gefunden")
            return false
        }
        guard !runningProfiles.contains(id), !isBusy(profile.displayUUID) else { return false }
        runningProfiles.insert(id)
        defer { runningProfiles.remove(id) }
        noteManualAction(profile.displayUUID)
        let target = direction == .toDevice ? "\(profile.name) (\(InputSource.label(profile.targetInput)))" : "Zum Mac"
        appendLog("Profil: \(target)")

        var ok = false
        do {
            let report = try await SwitchProfileRunner(environment: makeProfileEnvironment()).run(profile,
                                                                                                direction: direction)
            for w in report.warnings { appendLog("Profil \(profile.name): \(w)", level: .warning) }
            if report.inputRewrites > 0 {
                appendLog("Profil \(profile.name): Eingang \(report.inputRewrites)× erneut gesetzt")
            }
            ok = true
        } catch {
            fail("Profil \(profile.name) fehlgeschlagen: \(error)")
        }
        noteManualAction(profile.displayUUID)  // grace counts from the end of the action
        await refresh()
        await refreshDDC(uuid: profile.displayUUID)
        return ok
    }

    func runPrimaryProfile(direction: SwitchDirection) async {
        guard let profile = primaryProfile else {
            fail("Kein Profil konfiguriert")
            return
        }
        await runProfile(id: profile.id, direction: direction)
    }

    func togglePrimaryProfile() async {
        guard let profile = primaryProfile else {
            fail("Kein Profil konfiguriert")
            return
        }
        await runProfile(id: profile.id)
    }

    /// toDevice if the display is connected and (as far as known) shows the Mac, else toMac.
    func suggestedDirection(for profile: SwitchProfileConfig) -> SwitchDirection {
        guard display(uuid: profile.displayUUID)?.isEnabled == true else { return .toMac }
        if let input = ddcValues[profile.displayUUID]?.input, let mac = macInput(for: profile.displayUUID),
           input & 0xFF != mac & 0xFF {
            return .toMac
        }
        return .toDevice
    }

    /// Pause the watcher after a user-triggered action (nil = any display). No-op for the watcher's own actions.
    private func noteManualAction(_ uuid: String?) {
        guard let watcher else { return }
        if let uuid {
            guard uuid == watcher.uuid, !automationInFlight.contains(uuid) else { return }
        }
        Task { await watcher.suspendAfterManualAction() }
    }

    private func stopWatcher() {
        let old = watcher
        watcher = nil
        activeWatcherKey = nil
        watcherStatus = nil
        watcherGeneration += 1
        if let old {
            let previous = watcherStops
            watcherStops = Task {
                await previous?.value
                await old.stop()
            }
        }
    }

    private func automationSettingsChanged() {
        guard started else { return }
        if !settings.watcher.enabled {
            if watcher != nil || watcherState != .stopped { stopAutomation() }
            return
        }
        startAutomation()  // no-op if the effective config is unchanged
    }

    private func makeWatcherEnvironment(generation: Int) -> InputWatcherEnvironment {
        InputWatcherEnvironment(
            locate: { [weak self] uuid in await self?.watcherPresence(uuid) },
            readInput: InputWatcherEnvironment.ddcInputReader(ddc),
            readPower: InputWatcherEnvironment.ddcPowerReader(ddc),
            perform: { [weak self] action, uuid in
                await self?.performWatcherAction(action, uuid: uuid, generation: generation) ?? false
            },
            onUpdate: { [weak self] status in await self?.applyWatcherStatus(status, generation: generation) }
        )
    }

    private func makeProfileEnvironment() -> SwitchProfileEnvironment {
        let store = settingsStore
        return SwitchProfileEnvironment(
            ddc: ddc,
            macInput: { store.load().macInput(for: $0) },
            locate: { [weak self] uuid in await self?.presence(uuid) },
            validateDisconnect: { [weak self] uuid in
                guard let self else { throw CancellationError() }
                try await self.validateDisconnect(uuid)
            },
            disconnect: { [weak self] uuid in
                guard let self, await self.disconnect(uuid: uuid, origin: .profile) else {
                    throw AutomationActionError("Trennen fehlgeschlagen")
                }
            },
            connect: { [weak self] uuid in
                guard let self else { throw AutomationActionError("Verbinden fehlgeschlagen") }
                if await self.connect(uuid: uuid), let id = await self.display(uuid: uuid)?.id { return id }
                // Lost the busy check against a concurrent connect (watcher): wait for it, accept if online.
                if let id = await self.awaitOnline(uuid) { return id }
                throw AutomationActionError("Verbinden fehlgeschlagen")
            }
        )
    }

    /// Waits (max. 5 s) for another operation on the display to finish; returns its ID if it is enabled.
    private func awaitOnline(_ uuid: String) async -> CGDirectDisplayID? {
        let deadline = Date().addingTimeInterval(5)
        while isBusy(uuid), Date() < deadline { try? await Task.sleep(nanoseconds: 100_000_000) }
        await refresh()
        guard let d = display(uuid: uuid), d.isEnabled else { return nil }
        return d.id
    }

    private func applyWatcherStatus(_ status: InputWatcherStatus, generation: Int) {
        guard generation == watcherGeneration, watcher?.uuid == status.uuid else { return }
        let previous = watcherStatus?.phase
        watcherStatus = status
        if let input = status.lastInput { ddcValues[status.uuid, default: DDCValues()].input = input }
        if previous != nil, previous != status.phase, case .away(let input) = status.phase {
            appendLog("Automatik: \(display(uuid: status.uuid)?.name ?? status.uuid) auf \(InputSource.label(input)), bleibt verbunden",
                      level: .warning)
        }
        if previous != nil, previous != status.phase, status.phase == .poweredOff {
            appendLog("Automatik: \(display(uuid: status.uuid)?.name ?? status.uuid) ausgeschaltet (VCP 0xD6)")
        }
    }

    private func presence(_ uuid: String) async -> DisplayPresence? {
        guard let d = await controller.displays().first(where: { $0.uuid == uuid }) else { return nil }
        return DisplayPresence(displayID: d.id, isConnected: d.isEnabled)
    }

    /// Skips the tick while an operation runs; disabled displays count only if this app disconnected them.
    private func watcherPresence(_ uuid: String) async -> DisplayPresence? {
        guard !isBusy(uuid), runningProfiles.isEmpty, !screensAsleep, !DisplayRegistry.displaysAsleep() else {
            return nil
        }
        guard let p = await presence(uuid) else { return nil }
        if !p.isConnected {
            // Manual disconnects (card, sccli) are not reconnected automatically.
            guard let record = settingsStore.load().disconnectedDisplays[uuid], record.origin != .manual else {
                return nil
            }
        }
        return p
    }

    private func validateDisconnect(_ uuid: String) async throws {
        let list = await controller.displays()
        guard let target = list.first(where: { $0.uuid == uuid && $0.isEnabled }) else {
            throw DisplayControllerError.unknownDisplay(uuid)
        }
        let store = settingsStore
        let checker = DDCInputVisibilityChecker(ddc: ddc) { store.load().macInput(for: $0) }
        try await Task.detached { try DisplayToggler.validateDisable(target.id, in: list, visibility: checker) }.value
    }

    /// The calling watcher is still current, automation is on, and no other operation competes.
    private func watcherMayAct(_ uuid: String, generation: Int) -> Bool {
        generation == watcherGeneration && watcher != nil && settings.watcher.enabled && !terminationPrepared
            && runningProfiles.isEmpty && !isBusy(uuid) && !screensAsleep
    }

    private func setScreensAsleep(_ asleep: Bool) {
        wakeTask?.cancel()
        if asleep {
            if !screensAsleep { appendLog("Displays schlafen – Automatik pausiert") }
            screensAsleep = true
            return
        }
        wakeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(AppState.wakeGrace * 1_000_000_000))
            guard !Task.isCancelled, let self, self.screensAsleep else { return }
            self.screensAsleep = false
            self.appendLog("Displays wach – Automatik läuft weiter")
            await self.refresh()
        }
    }

    private func performWatcherAction(_ action: WatcherAction, uuid: String, generation: Int) async -> Bool {
        guard watcherMayAct(uuid, generation: generation) else { return false }
        automationInFlight.insert(uuid)
        defer { automationInFlight.remove(uuid) }
        let name = display(uuid: uuid)?.name ?? uuid
        switch action {
        case .disconnect:
            appendLog("Automatik: \(name) zeigt einen anderen Eingang, wird getrennt")
            do {
                try await validateDisconnect(uuid)
            } catch {
                appendLog("Automatik: \(name) wird nicht getrennt: \(error)", level: .warning)
                return false
            }
            guard watcherMayAct(uuid, generation: generation) else { return false }
            return await disconnect(uuid: uuid, origin: .watcher)
        case .reconnect:
            appendLog("Automatik: \(name) ist zurück auf dem Mac-Eingang, wird verbunden")
            guard await connect(uuid: uuid), let id = display(uuid: uuid)?.id,
                  let mac = macInput(for: uuid) else { return false }
            let result = await MacInputConfirmer.confirm(ddc: ddc, displayID: id, macInput: mac) { s in
                try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000))
            }
            if !result.confirmed {
                appendLog("Automatik: Mac-Eingang an \(name) nicht bestätigt", level: .warning)
            }
            return true
        }
    }

    private func launchSequence() async {
        observeSystemNotifications()
        checkBetterDisplay()
        if settings.profiles.isEmpty {
            updateSettings { $0.ensureDefaultProfiles() }
            appendLog("Standardprofil „Zum PC“ angelegt")
        }
        await refresh()
        if settings.reconnectAllOnLaunch { await launchReconnect() }
        await refresh()
        await refreshAllDDC()
        let hotkeys = HotkeyController(appState: self)
        hotkeys.register()
        self.hotkeys = hotkeys
        if settings.watcher.enabled { startAutomation() }
    }

    /// Reconnects persisted displays, except the watched one while it positively shows another input
    /// (it stays disconnected and the watcher reconnects it once it returns to the Mac).
    private func launchReconnect() async {
        let records = settingsStore.load().disconnectedDisplays.values.sorted { $0.disconnectedAt < $1.disconnectedAt }
        guard !records.isEmpty else { return }
        appendLog("Start: getrennte Displays werden geprüft")
        for record in records {
            if let foreign = await foreignInputOnLaunch(record) {
                appendLog("Start: \(record.name) bleibt getrennt (Eingang \(InputSource.label(foreign)))")
                continue
            }
            await connect(uuid: record.uuid)
        }
    }

    private func foreignInputOnLaunch(_ record: DisconnectedDisplayRecord) async -> UInt16? {
        let s = settings
        guard s.watcher.enabled, s.watchedDisplayUUID == record.uuid, let mac = s.macInput(for: record.uuid) else {
            return nil
        }
        let read = InputWatcherEnvironment.ddcInputReader(ddc)
        var foreign: UInt16?
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
            if let value = try? await read(record.lastDisplayID) {
                if value & 0xFF == mac & 0xFF { return nil }
                foreign = value
                break
            }
        }
        guard let foreign else { return nil }  // unknown: reconnect (safe default)
        // Same rule as validateDisable: stay disconnected only if another enabled display shows the Mac.
        let list = await controller.displays()
        let others = list.filter { $0.isEnabled && $0.uuid != record.uuid }
        let store = settingsStore
        let checker = DDCInputVisibilityChecker(ddc: ddc) { store.load().macInput(for: $0) }
        let visible = await Task.detached { others.contains { checker.isShowingMac($0) } }.value
        guard visible else {
            appendLog("Start: kein anderes Display zeigt den Mac – \(record.name) wird verbunden", level: .warning)
            return nil
        }
        return foreign
    }

    private func checkBetterDisplay() {
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.betterDisplayBundleID).isEmpty
        if running, !betterDisplayRunning {
            let message = "BetterDisplay läuft parallel – DDC- und Display-Konfiguration können sich gegenseitig stören"
            lastError = message
            appendLog(message, level: .warning)
        }
        betterDisplayRunning = running
    }

    private func observeSystemNotifications() {
        guard notificationTokens.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            let token = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                    .bundleIdentifier
                guard bundleID == AppState.betterDisplayBundleID else { return }
                MainActor.assumeIsolated { self?.checkBetterDisplay() }
            }
            notificationTokens.append((workspace, token))
        }
        for (name, asleep) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.willSleepNotification, true),
                               (NSWorkspace.screensDidWakeNotification, false), (NSWorkspace.didWakeNotification, false)] {
            let token = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setScreensAsleep(asleep) }
            }
            notificationTokens.append((workspace, token))
        }
        let center = NotificationCenter.default
        let active = center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                        queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.refreshAccessibility() }
        }
        notificationTokens.append((center, active))
        let token = center.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                       queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.terminationFallback() }
        }
        notificationTokens.append((center, token))
    }

    /// Fallback if `prepareForTermination` was not wired: blocks quitting for at most 8 s to reconnect displays.
    private func terminationFallback() {
        guard !terminationPrepared else { return }
        terminationPrepared = true
        stopWatcher()
        guard settings.reconnectAllOnQuit, !settingsStore.load().disconnectedDisplays.isEmpty else { return }
        let controller = controller
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            _ = await controller.reconnectAll()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 8)
    }

    // MARK: Private

    private func begin(_ uuid: String) -> Bool {
        guard !busy.contains(uuid) else { return false }
        busy.insert(uuid)
        return true
    }

    private func end(_ uuid: String) {
        busy.remove(uuid)
        noteManualAction(uuid)  // B2
    }

    private func fail(_ message: String) {
        lastError = message
        appendLog(message, level: .error)
    }

    private func logConnect(name: String, _ report: ConnectReport) {
        if report.alreadyConnected {
            appendLog("\(name) war bereits verbunden")
            return
        }
        var parts = ["\(name) verbunden"]
        if report.inputSwitched { parts.append("Eingang auf Mac gestellt") }
        if case .restored = report.arrangement { parts.append("Anordnung wiederhergestellt") }
        appendLog(parts.joined(separator: ", "))
        for w in report.warnings { appendLog("\(name): \(w)", level: .warning) }
    }

    private func enqueueWrite(uuid: String, vcp: VCPCode, value: UInt16) {
        let key = WriteKey(uuid: uuid, vcp: vcp.rawValue)
        pendingWrites[key] = value
        guard !writers.contains(key) else { return }
        writers.insert(key)
        Task { await drainWrites(key) }
    }

    private func drainWrites(_ key: WriteKey) async {
        defer { writers.remove(key) }
        while let value = pendingWrites.removeValue(forKey: key) {
            guard let id = display(uuid: key.uuid)?.id else { return }
            let ddc = ddc
            do {
                try await Task.detached { try ddc.write(vcp: key.vcp, value: value, for: id) }.value
            } catch {
                ddcValues[key.uuid, default: DDCValues()].lastError = "\(error)"
                appendLog(String(format: "DDC 0x%02X: %@", key.vcp, "\(error)"), level: .warning)
            }
        }
    }
}

/// B2: failure of an AppState action that already logged its details.
struct AutomationActionError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
