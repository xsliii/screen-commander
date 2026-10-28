import CoreGraphics
import Foundation

/// A display that this app disconnected in macOS; needed to re-enable it (also after relaunch).
/// Who disconnected a display; decides whether the watcher may reconnect it automatically.
public enum DisconnectOrigin: String, Codable, Sendable {
    /// Card toggle, sccli: never reconnected automatically by the watcher.
    case manual
    case profile
    case watcher
}

public struct DisconnectedDisplayRecord: Codable, Sendable, Equatable {
    public var uuid: String
    public var lastDisplayID: UInt32
    public var name: String
    public var vendor: UInt32
    public var model: UInt32
    public var serial: UInt32
    public var bounds: CGRect
    public var arrangement: DisplayArrangementSnapshot
    public var disconnectedAt: Date
    /// nil for records written before this field existed (treated as automatic).
    public var origin: DisconnectOrigin?
    /// Windows that were on the display before the disconnect (for restore after an app relaunch).
    public var windowLayout: WindowLayoutSnapshot?

    public init(uuid: String, lastDisplayID: UInt32, name: String, vendor: UInt32 = 0, model: UInt32 = 0,
                serial: UInt32 = 0, bounds: CGRect = .zero, arrangement: DisplayArrangementSnapshot,
                disconnectedAt: Date = Date(), origin: DisconnectOrigin? = nil) {
        self.uuid = uuid
        self.lastDisplayID = lastDisplayID
        self.name = name
        self.vendor = vendor
        self.model = model
        self.serial = serial
        self.bounds = bounds
        self.arrangement = arrangement
        self.disconnectedAt = disconnectedAt
        self.origin = origin
    }

    public init(display: DisplayInfo, arrangement: DisplayArrangementSnapshot, at date: Date = Date(),
                origin: DisconnectOrigin? = nil) {
        self.init(uuid: display.uuid, lastDisplayID: display.id, name: display.name, vendor: display.vendor,
                  model: display.model, serial: display.serial, bounds: display.bounds,
                  arrangement: arrangement, disconnectedAt: date, origin: origin)
    }

    /// Placeholder entry for display lists (isEnabled = false).
    public var displayInfo: DisplayInfo {
        DisplayInfo(id: lastDisplayID, uuid: uuid, name: name, isMain: false, isEnabled: false, isBuiltin: false,
                    bounds: bounds, vendor: vendor, model: model, serial: serial, mode: nil)
    }

    public var ddcHint: DDCDisplayHint {
        DDCDisplayHint(id: lastDisplayID, productName: name, vendor: vendor, model: model, serial: serial)
    }
}

public struct DisplayPreferences: Codable, Sendable, Equatable {
    /// VCP 0x60 value of the input this Mac is connected to. nil = unknown (display assumed visible).
    public var macInput: UInt16?
    /// Input values offered in menus.
    public var inputs: [UInt16]

    public init(macInput: UInt16? = nil, inputs: [UInt16] = []) {
        self.macInput = macInput
        self.inputs = inputs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        macInput = try c.decodeIfPresent(UInt16.self, forKey: .macInput)
        inputs = try c.decodeIfPresent([UInt16].self, forKey: .inputs) ?? []
    }
}

/// Kombi-Aktion: switch `displayUUID` to `targetInput` and (optionally) disconnect it in macOS.
/// The way back uses the display's `macInput`.
public struct SwitchProfileConfig: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var displayUUID: String
    public var targetInput: UInt16
    public var disconnectDisplay: Bool

    public init(id: UUID = UUID(), name: String, displayUUID: String, targetInput: UInt16,
                disconnectDisplay: Bool = true) {
        self.id = id
        self.name = name
        self.displayUUID = displayUUID
        self.targetInput = targetInput
        self.disconnectDisplay = disconnectDisplay
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        displayUUID = try c.decode(String.self, forKey: .displayUUID)
        targetInput = try c.decode(UInt16.self, forKey: .targetInput)
        disconnectDisplay = try c.decodeIfPresent(Bool.self, forKey: .disconnectDisplay) ?? true
    }
}

public struct WatcherConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    /// Display whose VCP 0x60 is polled; nil = none selected.
    public var displayUUID: String?
    public var interval: TimeInterval
    /// Identical consecutive readings required before a change counts.
    public var debounceCount: Int
    /// Disconnect the display when it leaves the Mac input.
    public var autoDisconnect: Bool
    /// Reconnect the display when it returns to the Mac input.
    public var autoReconnect: Bool

    public init(enabled: Bool = false, displayUUID: String? = nil, interval: TimeInterval = 1.0,
                debounceCount: Int = 3, autoDisconnect: Bool = true, autoReconnect: Bool = true) {
        self.enabled = enabled
        self.displayUUID = displayUUID
        self.interval = interval
        self.debounceCount = debounceCount
        self.autoDisconnect = autoDisconnect
        self.autoReconnect = autoReconnect
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = WatcherConfig()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        displayUUID = try c.decodeIfPresent(String.self, forKey: .displayUUID)
        interval = try c.decodeIfPresent(TimeInterval.self, forKey: .interval) ?? d.interval
        debounceCount = try c.decodeIfPresent(Int.self, forKey: .debounceCount) ?? d.debounceCount
        autoDisconnect = try c.decodeIfPresent(Bool.self, forKey: .autoDisconnect) ?? d.autoDisconnect
        autoReconnect = try c.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? d.autoReconnect
    }
}

public struct AppSettings: Codable, Sendable, Equatable {
    public static let suiteName = "de.coding9.screencommander"
    public static let zowieUUID = "4CD333CD-E1AB-4CB1-8D96-2A8F09D95EA3"

    /// Keyed by display UUID.
    public var disconnectedDisplays: [String: DisconnectedDisplayRecord]
    public var profiles: [SwitchProfileConfig]
    public var watcher: WatcherConfig
    /// Keyed by display UUID.
    public var displayPreferences: [String: DisplayPreferences]
    public var reconnectAllOnLaunch: Bool
    public var reconnectAllOnQuit: Bool
    /// Save windows before a disconnect and move them back after the connect (needs Accessibility).
    public var restoreWindows: Bool

    public init(
        disconnectedDisplays: [String: DisconnectedDisplayRecord] = [:],
        profiles: [SwitchProfileConfig] = [],
        watcher: WatcherConfig = WatcherConfig(),
        displayPreferences: [String: DisplayPreferences] = AppSettings.defaultDisplayPreferences,
        reconnectAllOnLaunch: Bool = true,
        reconnectAllOnQuit: Bool = true,
        restoreWindows: Bool = true
    ) {
        self.disconnectedDisplays = disconnectedDisplays
        self.profiles = profiles
        self.watcher = watcher
        self.displayPreferences = displayPreferences
        self.reconnectAllOnLaunch = reconnectAllOnLaunch
        self.reconnectAllOnQuit = reconnectAllOnQuit
        self.restoreWindows = restoreWindows
    }

    public static let defaultDisplayPreferences: [String: DisplayPreferences] = [
        zowieUUID: DisplayPreferences(macInput: InputSource.displayPort1.rawValue,
                                      inputs: [0x0F, 0x03, 0x11, 0x12]),
    ]

    public static let `default` = AppSettings()

    public func macInput(for uuid: String) -> UInt16? { displayPreferences[uuid]?.macInput }

    public func inputOptions(for uuid: String) -> [UInt16] {
        let configured = displayPreferences[uuid]?.inputs ?? []
        return configured.isEmpty ? [0x0F, 0x10, 0x11, 0x12] : configured
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        disconnectedDisplays = try c.decodeIfPresent([String: DisconnectedDisplayRecord].self,
                                                     forKey: .disconnectedDisplays) ?? [:]
        profiles = try c.decodeIfPresent([SwitchProfileConfig].self, forKey: .profiles) ?? []
        watcher = try c.decodeIfPresent(WatcherConfig.self, forKey: .watcher) ?? d.watcher
        displayPreferences = try c.decodeIfPresent([String: DisplayPreferences].self,
                                                   forKey: .displayPreferences) ?? d.displayPreferences
        reconnectAllOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .reconnectAllOnLaunch) ?? d.reconnectAllOnLaunch
        reconnectAllOnQuit = try c.decodeIfPresent(Bool.self, forKey: .reconnectAllOnQuit) ?? d.reconnectAllOnQuit
        restoreWindows = try c.decodeIfPresent(Bool.self, forKey: .restoreWindows) ?? d.restoreWindows
    }
}

public protocol SettingsStoring: AnyObject, Sendable {
    func load() -> AppSettings
    func save(_ settings: AppSettings)
    /// Atomic read-modify-write; returns the saved value.
    @discardableResult
    func update(_ body: (inout AppSettings) -> Void) -> AppSettings
}

/// JSON-encoded `AppSettings` in the shared defaults domain (app and sccli see the same data).
public final class AppSettingsStore: SettingsStoring, @unchecked Sendable {
    public static let key = "appSettings.v1"

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults ?? Self.sharedDefaults()
    }

    /// Using the own bundle ID as suite name is not supported, so the app itself uses `.standard`.
    public static func sharedDefaults() -> UserDefaults {
        if Bundle.main.bundleIdentifier == AppSettings.suiteName { return .standard }
        return UserDefaults(suiteName: AppSettings.suiteName) ?? .standard
    }

    public func load() -> AppSettings {
        lock.withLock { loadUnlocked() }
    }

    public func save(_ settings: AppSettings) {
        lock.withLock { saveUnlocked(settings) }
    }

    @discardableResult
    public func update(_ body: (inout AppSettings) -> Void) -> AppSettings {
        lock.withLock {
            var s = loadUnlocked()
            body(&s)
            saveUnlocked(s)
            return s
        }
    }

    private func loadUnlocked() -> AppSettings {
        guard let data = defaults.data(forKey: Self.key) else { return .default }
        guard let s = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            // Keep undecodable data for inspection instead of losing it on the next save.
            defaults.set(data, forKey: Self.key + ".corrupt")
            return .default
        }
        return s
    }

    private func saveUnlocked(_ settings: AppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

public final class InMemorySettingsStore: SettingsStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: AppSettings

    public init(_ value: AppSettings = .default) { self.value = value }

    public func load() -> AppSettings { lock.withLock { value } }
    public func save(_ settings: AppSettings) { lock.withLock { value = settings } }

    @discardableResult
    public func update(_ body: (inout AppSettings) -> Void) -> AppSettings {
        lock.withLock {
            body(&value)
            return value
        }
    }
}
