import CoreGraphics
import Foundation

/// Live display state as seen by macOS.
public protocol DisplaySystem: Sendable {
    func liveDisplays() -> [DisplayInfo]
    func displayID(forUUID uuid: String) -> CGDirectDisplayID?
}

public struct CGDisplaySystem: DisplaySystem {
    private let registry: DisplayRegistry

    public init(registry: DisplayRegistry = DisplayRegistry()) { self.registry = registry }

    public func liveDisplays() -> [DisplayInfo] { registry.listDisplays() }
    public func displayID(forUUID uuid: String) -> CGDirectDisplayID? { DisplayRegistry.displayID(forUUID: uuid) }
}

public enum DisplayControllerError: Error, Equatable, CustomStringConvertible {
    case unknownDisplay(String)
    case alreadyDisconnected(String)
    case connectTimeout(String)

    public var description: String {
        switch self {
        case .unknownDisplay(let uuid): "unknown display \(uuid)"
        case .alreadyDisconnected(let uuid): "display \(uuid) is already disconnected"
        case .connectTimeout(let uuid): "display \(uuid) did not come back online"
        }
    }
}

public struct ConnectReport: Sendable, Equatable {
    public var uuid: String
    public var displayID: CGDirectDisplayID
    /// Display was already enabled; only stale persistence was removed.
    public var alreadyConnected: Bool
    /// VCP 0x60 was written to the display's Mac input.
    public var inputSwitched: Bool
    public var arrangement: ArrangementRestoreOutcome
    /// Non-fatal problems (e.g. DDC input switch failed).
    public var warnings: [String]
}

/// Facade for disconnect/connect with persistence, arrangement restore and safety rules.
/// Operations are serialized; blocking work (SkyLight, DDC) runs on the actor, not the main thread.
public actor DisplayController {
    public struct Timing: Sendable {
        public var connectTimeout: TimeInterval = 3.0
        public var pollInterval: TimeInterval = 0.1
        /// Wait after the display is online before restoring the arrangement.
        public var settleDelay: TimeInterval = 0.3
        /// Records younger than this are kept even if the display shows up as enabled.
        public var staleRecordGrace: TimeInterval = 15
        public init() {}
    }

    public nonisolated let settings: SettingsStoring
    public nonisolated let ddc: DDCControlling?
    private let system: DisplaySystem
    private let toggler: DisplayControlling
    private let originApplier: DisplayOriginApplying
    private let timing: Timing

    private var running = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(system: DisplaySystem, toggler: DisplayControlling, originApplier: DisplayOriginApplying,
                settings: SettingsStoring, ddc: DDCControlling?, timing: Timing = Timing()) {
        self.system = system
        self.toggler = toggler
        self.originApplier = originApplier
        self.settings = settings
        self.ddc = ddc
        self.timing = timing
    }

    /// Production wiring: SkyLight toggler with the DDC-based visibility rule.
    public init(settings: SettingsStoring = AppSettingsStore(), ddc: DDCService? = DDCService(),
                registry: DisplayRegistry = DisplayRegistry(), timing: Timing = Timing()) {
        let system = CGDisplaySystem(registry: registry)
        let visibility = ddc.map { service in
            DDCInputVisibilityChecker(ddc: service) { [settings] uuid in settings.load().macInput(for: uuid) }
        }
        let toggler = DisplayToggler(listProvider: { system.liveDisplays() }, applier: SkyLightDisplayApplier(),
                                     visibility: visibility)
        self.init(system: system, toggler: toggler, originApplier: CGDisplayOriginApplier(),
                  settings: settings, ddc: ddc, timing: timing)
    }

    // MARK: - Queries

    /// Live displays plus displays this app disconnected (isEnabled = false, name/bounds from persistence).
    public func displays() -> [DisplayInfo] {
        let live = system.liveDisplays()
        let records = pruneStaleRecords(live: live)
        let liveUUIDs = Set(live.map(\.uuid))
        let offline = records.values.filter { !liveUUIDs.contains($0.uuid) }.sorted { $0.name < $1.name }
        return live + offline.map(\.displayInfo)
    }

    public nonisolated func disconnectedRecords() -> [DisconnectedDisplayRecord] {
        Array(settings.load().disconnectedDisplays.values)
    }

    public nonisolated func availableModes(for displayID: CGDirectDisplayID) -> [DisplayMode] {
        DisplayModes.available(for: displayID)
    }

    // MARK: - Operations

    /// Snapshot arrangement -> persist -> disable (safety rules in the toggler). Persistence is rolled back on failure.
    @discardableResult
    public func disconnect(uuid: String, origin: DisconnectOrigin = .manual) async throws -> DisconnectedDisplayRecord {
        await acquire()
        defer { release() }

        let live = system.liveDisplays()
        guard let target = live.first(where: { $0.uuid == uuid }) else {
            if settings.load().disconnectedDisplays[uuid] != nil { throw DisplayControllerError.alreadyDisconnected(uuid) }
            throw DisplayControllerError.unknownDisplay(uuid)
        }
        guard target.isEnabled else { throw DisplayControllerError.alreadyDisconnected(uuid) }

        let record = DisconnectedDisplayRecord(display: target, arrangement: DisplayArrangement.capture(live),
                                               origin: origin)
        let previous = settings.load().disconnectedDisplays[uuid]
        settings.update { $0.disconnectedDisplays[uuid] = record }
        do {
            try toggler.setEnabled(false, for: target.id)
        } catch {
            settings.update { $0.disconnectedDisplays[uuid] = previous }
            throw error
        }
        updateDDCHints()
        return record
    }

    /// Enable (persisted ID, then UUID lookup) -> poll until online -> switch to Mac input (DDC, best effort)
    /// -> restore arrangement -> drop persistence.
    @discardableResult
    public func connect(uuid: String, switchToMacInput: Bool = true) async throws -> ConnectReport {
        await acquire()
        defer { release() }
        return try await connectLocked(uuid: uuid, switchToMacInput: switchToMacInput)
    }

    /// Connects every persisted display. Result per UUID.
    public func reconnectAll(switchToMacInput: Bool = true) async -> [String: Result<ConnectReport, Error>] {
        await acquire()
        defer { release() }
        var results: [String: Result<ConnectReport, Error>] = [:]
        let records = settings.load().disconnectedDisplays.values.sorted { $0.disconnectedAt < $1.disconnectedAt }
        for record in records {
            do {
                results[record.uuid] = .success(try await connectLocked(uuid: record.uuid,
                                                                        switchToMacInput: switchToMacInput))
            } catch {
                results[record.uuid] = .failure(error)
            }
        }
        return results
    }

    public func setMode(_ mode: DisplayMode, uuid: String) async throws {
        await acquire()
        defer { release() }
        guard let display = system.liveDisplays().first(where: { $0.uuid == uuid && $0.isEnabled }) else {
            throw DisplayControllerError.unknownDisplay(uuid)
        }
        try DisplayModes.set(mode, for: display.id)
    }

    // MARK: - Internals

    private func connectLocked(uuid: String, switchToMacInput: Bool) async throws -> ConnectReport {
        let record = settings.load().disconnectedDisplays[uuid]
        if let live = system.liveDisplays().first(where: { $0.uuid == uuid && $0.isEnabled }) {
            settings.update { $0.disconnectedDisplays[uuid] = nil }
            updateDDCHints()
            return ConnectReport(uuid: uuid, displayID: live.id, alreadyConnected: true, inputSwitched: false,
                                 arrangement: .unchanged, warnings: [])
        }

        var candidates: [CGDirectDisplayID] = []
        if let record { candidates.append(record.lastDisplayID) }
        if let id = system.displayID(forUUID: uuid), !candidates.contains(id) { candidates.append(id) }
        guard !candidates.isEmpty else { throw DisplayControllerError.unknownDisplay(uuid) }

        var online: DisplayInfo?
        var lastError: Error = DisplayControllerError.connectTimeout(uuid)
        for id in candidates {
            do {
                try toggler.setEnabled(true, for: id)
            } catch {
                lastError = error
                continue
            }
            if let display = await waitUntilEnabled(uuid: uuid) {
                online = display
                break
            }
            lastError = DisplayControllerError.connectTimeout(uuid)
        }
        guard let online else { throw lastError }
        (ddc as? DDCService)?.invalidateMisses()  // the display may only now be matchable

        var warnings: [String] = []
        var inputSwitched = false
        if switchToMacInput, let mac = settings.load().macInput(for: uuid), let ddc {
            // Without a signal the monitor auto-switches to another input; it does not come back by itself.
            let current = try? ddc.read(vcp: VCPCode.inputSource.rawValue, for: online.id).current
            if current.map({ $0 & 0xFF != mac & 0xFF }) ?? true {
                do {
                    try ddc.write(vcp: VCPCode.inputSource.rawValue, value: mac, for: online.id)
                    inputSwitched = true
                } catch {
                    warnings.append("input switch failed: \(error)")
                }
            }
        }

        if timing.settleDelay > 0 { await sleep(timing.settleDelay) }
        let outcome = record.map {
            DisplayArrangement.restore($0.arrangement, current: system.liveDisplays(), applier: originApplier)
        } ?? .skipped("no saved arrangement")
        if case .failed(let why) = outcome { warnings.append(why) }

        settings.update { $0.disconnectedDisplays[uuid] = nil }
        updateDDCHints()
        return ConnectReport(uuid: uuid, displayID: online.id, alreadyConnected: false,
                             inputSwitched: inputSwitched, arrangement: outcome, warnings: warnings)
    }

    /// The reconfiguration callback is unreliable on enable, so poll.
    private func waitUntilEnabled(uuid: String) async -> DisplayInfo? {
        let deadline = Date().addingTimeInterval(timing.connectTimeout)
        while true {
            if let d = system.liveDisplays().first(where: { $0.uuid == uuid && $0.isEnabled }) { return d }
            if Date() >= deadline { return nil }
            await sleep(timing.pollInterval)
        }
    }

    private func pruneStaleRecords(live: [DisplayInfo]) -> [String: DisconnectedDisplayRecord] {
        let enabled = Set(live.filter(\.isEnabled).map(\.uuid))
        let cutoff = Date().addingTimeInterval(-timing.staleRecordGrace)
        var records = settings.load().disconnectedDisplays
        let stale = records.values.filter { enabled.contains($0.uuid) && $0.disconnectedAt < cutoff }.map(\.uuid)
        if !stale.isEmpty {
            records = settings.update { s in stale.forEach { s.disconnectedDisplays[$0] = nil } }.disconnectedDisplays
        }
        updateDDCHints(records)
        return records
    }

    private func updateDDCHints(_ records: [String: DisconnectedDisplayRecord]? = nil) {
        guard let service = ddc as? DDCService else { return }
        let all = records ?? settings.load().disconnectedDisplays
        service.setOfflineHints(all.values.map(\.ddcHint))
    }

    private func sleep(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }

    private func acquire() async {
        if !running {
            running = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            running = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
