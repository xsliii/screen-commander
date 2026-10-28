import CoreGraphics
import Foundation

public enum SwitchDirection: String, Sendable, CaseIterable {
    /// Switch to the profile's target input, then disconnect in macOS.
    case toDevice
    /// Switch back to the Mac input, connect, confirm the input.
    case toMac
}

public enum SwitchProfileError: Error, Equatable, CustomStringConvertible {
    case displayNotFound(String)
    case noMacInput(String)
    case inputWriteFailed(String)

    public var description: String {
        switch self {
        case .displayNotFound(let uuid): "Display \(uuid) nicht gefunden"
        case .noMacInput(let uuid): "Kein Mac-Eingang für \(uuid) konfiguriert"
        case .inputWriteFailed(let why): "Eingang konnte nicht gesetzt werden: \(why)"
        }
    }
}

public struct SwitchProfileReport: Equatable, Sendable {
    public var direction: SwitchDirection
    public var inputWritten: Bool = false
    public var disconnected: Bool = false
    public var connected: Bool = false
    /// Mac input read back after connecting (toMac only).
    public var inputConfirmed: Bool = false
    /// Extra 0x60 writes needed because the monitor hunted away.
    public var inputRewrites: Int = 0
    public var warnings: [String] = []
}

public struct SwitchProfileEnvironment: Sendable {
    public var ddc: DDCControlling
    public var macInput: @Sendable (_ uuid: String) -> UInt16?
    public var locate: @Sendable (_ uuid: String) async -> DisplayPresence?
    /// Throws if the safety rule would refuse disconnecting (checked before touching the input).
    public var validateDisconnect: @Sendable (_ uuid: String) async throws -> Void
    public var disconnect: @Sendable (_ uuid: String) async throws -> Void
    /// Returns the live display ID once online.
    public var connect: @Sendable (_ uuid: String) async throws -> CGDirectDisplayID
    public var sleep: @Sendable (TimeInterval) async -> Void

    public init(ddc: DDCControlling,
                macInput: @escaping @Sendable (String) -> UInt16?,
                locate: @escaping @Sendable (String) async -> DisplayPresence?,
                validateDisconnect: @escaping @Sendable (String) async throws -> Void,
                disconnect: @escaping @Sendable (String) async throws -> Void,
                connect: @escaping @Sendable (String) async throws -> CGDirectDisplayID,
                sleep: @escaping @Sendable (TimeInterval) async -> Void = { s in
                    try? await Task.sleep(nanoseconds: UInt64(max(0, s) * 1_000_000_000))
                }) {
        self.ddc = ddc
        self.macInput = macInput
        self.locate = locate
        self.validateDisconnect = validateDisconnect
        self.disconnect = disconnect
        self.connect = connect
        self.sleep = sleep
    }
}

/// Kombi-Aktion. "Zum Gerät": input -> wait -> disconnect. "Zum Mac": input -> connect -> confirm input.
public struct SwitchProfileRunner: Sendable {
    public struct Timing: Sendable {
        /// Between the input write and the disconnect.
        public var settleBeforeDisconnect: TimeInterval = 0.5
        public var confirmAttempts = 3
        public var confirmDelay: TimeInterval = 1.0
        public init() {}
    }

    public let env: SwitchProfileEnvironment
    public let timing: Timing

    public init(environment: SwitchProfileEnvironment, timing: Timing = Timing()) {
        self.env = environment
        self.timing = timing
    }

    public func run(_ profile: SwitchProfileConfig, direction: SwitchDirection) async throws -> SwitchProfileReport {
        switch direction {
        case .toDevice: try await toDevice(profile)
        case .toMac: try await toMac(profile)
        }
    }

    private func toDevice(_ profile: SwitchProfileConfig) async throws -> SwitchProfileReport {
        let uuid = profile.displayUUID
        var report = SwitchProfileReport(direction: .toDevice)
        guard let presence = await env.locate(uuid) else { throw SwitchProfileError.displayNotFound(uuid) }
        let disconnect = profile.disconnectDisplay && presence.isConnected
        // Refuse before switching the input, otherwise the display would end up connected but invisible.
        // Also without disconnect: a connected display on a foreign input is as good as gone.
        if presence.isConnected { try await env.validateDisconnect(uuid) }

        do {
            try await write(profile.targetInput, presence.displayID)
            report.inputWritten = true
        } catch {
            throw SwitchProfileError.inputWriteFailed("\(error)")
        }
        guard disconnect else { return report }

        await env.sleep(timing.settleBeforeDisconnect)
        do {
            try await env.disconnect(uuid)
            report.disconnected = true
        } catch {
            if let mac = env.macInput(uuid) { try? await write(mac, presence.displayID) }  // keep the Mac visible
            throw error
        }
        return report
    }

    private func toMac(_ profile: SwitchProfileConfig) async throws -> SwitchProfileReport {
        let uuid = profile.displayUUID
        var report = SwitchProfileReport(direction: .toMac)
        guard let mac = env.macInput(uuid) else { throw SwitchProfileError.noMacInput(uuid) }
        guard let presence = await env.locate(uuid) else { throw SwitchProfileError.displayNotFound(uuid) }

        // DDC also works while disconnected; the DP signal must be selected before macOS enables the display.
        do {
            try await write(mac, presence.displayID)
            report.inputWritten = true
        } catch {
            report.warnings.append("Eingang vor dem Verbinden: \(error)")
        }

        var id = presence.displayID
        if !presence.isConnected {
            id = try await env.connect(uuid)
            report.connected = true
        }

        let result = await MacInputConfirmer.confirm(ddc: env.ddc, displayID: id, macInput: mac,
                                                     attempts: timing.confirmAttempts, delay: timing.confirmDelay,
                                                     sleep: env.sleep)
        report.inputConfirmed = result.confirmed
        report.inputRewrites = result.rewrites
        if !result.confirmed { report.warnings.append("Mac-Eingang nicht bestätigt") }
        return report
    }

    private func write(_ value: UInt16, _ id: CGDirectDisplayID) async throws {
        let ddc = env.ddc
        try await Task.detached { try ddc.write(vcp: VCPCode.inputSource.rawValue, value: value, for: id) }.value
    }
}

/// After connecting, the monitor may still hunt for another input: read 0x60 and re-set it if needed.
public enum MacInputConfirmer {
    public struct Result: Equatable, Sendable {
        public var confirmed: Bool
        public var rewrites: Int
    }

    public static func confirm(ddc: DDCControlling, displayID: CGDirectDisplayID, macInput: UInt16,
                               attempts: Int = 3, delay: TimeInterval = 1.0,
                               sleep: @Sendable (TimeInterval) async -> Void) async -> Result {
        var rewrites = 0
        for attempt in 0...max(0, attempts) {
            if attempt > 0 { await sleep(delay) }
            let current = try? await Task.detached {
                try ddc.read(vcp: VCPCode.inputSource.rawValue, for: displayID).current
            }.value
            if let current, current & 0xFF == macInput & 0xFF { return Result(confirmed: true, rewrites: rewrites) }
            guard attempt < attempts else { break }
            // Read errors are transient during switching; only rewrite on a valid foreign value.
            if current != nil {
                if (try? await Task.detached {
                    try ddc.write(vcp: VCPCode.inputSource.rawValue, value: macInput, for: displayID)
                }.value) != nil {
                    rewrites += 1
                }
            }
        }
        return Result(confirmed: false, rewrites: rewrites)
    }
}

// MARK: - Defaults

extension SwitchProfileConfig {
    public static let zowieDefaultID = UUID(uuidString: "5C0E0001-0000-4000-8000-000000000001")!

    /// "Zum PC": ZOWIE to HDMI 1, disconnect in macOS.
    public static var zowieDefault: SwitchProfileConfig {
        SwitchProfileConfig(id: zowieDefaultID, name: "Zum PC", displayUUID: AppSettings.zowieUUID,
                            targetInput: InputSource.hdmi1.rawValue, disconnectDisplay: true)
    }
}

extension AppSettings {
    /// Adds the ZOWIE default profile if no profiles exist. Returns true if something changed.
    @discardableResult
    public mutating func ensureDefaultProfiles() -> Bool {
        guard profiles.isEmpty else { return false }
        profiles = [.zowieDefault]
        return true
    }

    /// Watched display: configured one, else the ZOWIE.
    public var watchedDisplayUUID: String { watcher.displayUUID ?? AppSettings.zowieUUID }
}
