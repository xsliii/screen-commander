import CoreGraphics
import Foundation

public enum DisplayToggleError: Error, Equatable, CustomStringConvertible {
    case displayNotFound(CGDirectDisplayID)
    case lastActiveDisplay(CGDirectDisplayID)
    /// Other displays are enabled, but none of them is known to show this Mac.
    case noVisibleDisplayRemaining(CGDirectDisplayID)
    case bridgeUnavailable(String)
    case beginFailed(CGError)
    case configureFailed(CGError)
    case completeFailed(permanently: CGError, forSession: CGError)

    public var description: String {
        switch self {
        case .displayNotFound(let id): return "display \(id) not found"
        case .lastActiveDisplay(let id): return "refusing to disable \(id): it is the last active display"
        case .noVisibleDisplayRemaining(let id):
            return "refusing to disable \(id): no other display is showing this Mac"
        case .bridgeUnavailable(let msg): return "private API unavailable: \(msg)"
        case .beginFailed(let e): return "CGBeginDisplayConfiguration failed (\(e.rawValue))"
        case .configureFailed(let e): return "ConfigureDisplayEnabled failed (\(e.rawValue))"
        case .completeFailed(let p, let s):
            return "CGCompleteDisplayConfiguration failed (permanently: \(p.rawValue), forSession: \(s.rawValue))"
        }
    }
}

/// Applies an enable/disable request to WindowServer; returns the option that succeeded.
public protocol DisplayEnableApplying: Sendable {
    func apply(enabled: Bool, for displayID: CGDirectDisplayID) throws -> CGConfigureOption
}

/// Connects/disconnects displays in macOS, enforcing safety rules.
public final class DisplayToggler: DisplayControlling, @unchecked Sendable {
    private let listProvider: @Sendable () throws -> [DisplayInfo]
    private let applier: DisplayEnableApplying
    private let visibility: DisplayVisibilityChecking?
    private let lock = NSLock()
    private var _lastOption: CGConfigureOption?
    /// Option used by the last successful apply (diagnostics).
    public var lastOption: CGConfigureOption? { lock.withLock { _lastOption } }

    public init(
        listProvider: @escaping @Sendable () throws -> [DisplayInfo],
        applier: DisplayEnableApplying,
        visibility: DisplayVisibilityChecking? = nil
    ) {
        self.listProvider = listProvider
        self.applier = applier
        self.visibility = visibility
    }

    public convenience init(registry: DisplayRegistry = DisplayRegistry(),
                            visibility: DisplayVisibilityChecking? = nil) {
        self.init(listProvider: { registry.listDisplays() }, applier: SkyLightDisplayApplier(), visibility: visibility)
    }

    public func listDisplays() throws -> [DisplayInfo] {
        try listProvider()
    }

    public func setEnabled(_ enabled: Bool, for displayID: CGDirectDisplayID) throws {
        if !enabled {
            try Self.validateDisable(displayID, in: try listProvider(), visibility: visibility)
        }
        let option = try applier.apply(enabled: enabled, for: displayID)
        lock.withLock { _lastOption = option }
    }

    /// Safety rule: never disable the last active display, never disable unknown displays.
    /// Disabling is allowed only if another enabled display remains that (if checkable) shows this Mac.
    public static func validateDisable(_ displayID: CGDirectDisplayID, in displays: [DisplayInfo],
                                       visibility: DisplayVisibilityChecking? = nil) throws {
        guard displays.contains(where: { $0.id == displayID }) else {
            throw DisplayToggleError.displayNotFound(displayID)
        }
        let remaining = displays.filter { $0.isEnabled && $0.id != displayID }
        guard !remaining.isEmpty else {
            throw DisplayToggleError.lastActiveDisplay(displayID)
        }
        if let visibility, !remaining.contains(where: { visibility.isShowingMac($0) }) {
            throw DisplayToggleError.noVisibleDisplayRemaining(displayID)
        }
    }
}

/// Real applier: CGBegin -> *ConfigureDisplayEnabled -> CGComplete (.permanently, fallback .forSession).
public struct SkyLightDisplayApplier: DisplayEnableApplying {
    public init() {}

    public func apply(enabled: Bool, for displayID: CGDirectDisplayID) throws -> CGConfigureOption {
        let bridge: SkyLightBridge
        switch SkyLightBridge.shared {
        case .success(let b): bridge = b
        case .failure(let e): throw DisplayToggleError.bridgeUnavailable(e.description)
        }

        let permanent = try run(bridge, enabled: enabled, id: displayID, option: .permanently)
        if permanent == .success { return .permanently }
        let session = try run(bridge, enabled: enabled, id: displayID, option: .forSession)
        if session == .success { return .forSession }
        throw DisplayToggleError.completeFailed(permanently: permanent, forSession: session)
    }

    /// Returns the result of CGCompleteDisplayConfiguration; throws on begin/configure failure.
    private func run(
        _ bridge: SkyLightBridge, enabled: Bool, id: CGDirectDisplayID, option: CGConfigureOption
    ) throws -> CGError {
        var config: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&config)
        guard begin == .success, let config else { throw DisplayToggleError.beginFailed(begin) }
        let configured = bridge.configureDisplayEnabled(config, display: id, enabled: enabled)
        guard configured == .success else {
            CGCancelDisplayConfiguration(config)
            throw DisplayToggleError.configureFailed(configured)
        }
        return CGCompleteDisplayConfiguration(config, option)
    }
}

/// Answers whether an enabled display actually shows this Mac (vs. another input source).
public protocol DisplayVisibilityChecking: Sendable {
    /// Return false only when it is positively known that the display shows something else.
    func isShowingMac(_ display: DisplayInfo) -> Bool
}

/// Reads VCP 0xD6 (power) and, for displays with a known Mac input, VCP 0x60. DDC failure counts as visible.
public struct DDCInputVisibilityChecker: DisplayVisibilityChecking {
    private let ddc: DDCControlling
    private let macInput: @Sendable (String) -> UInt16?

    public init(ddc: DDCControlling, macInput: @escaping @Sendable (_ uuid: String) -> UInt16?) {
        self.ddc = ddc
        self.macInput = macInput
    }

    public func isShowingMac(_ display: DisplayInfo) -> Bool {
        if let power = try? ddc.read(vcp: VCPCode.powerMode.rawValue, for: display.id).current,
           !PowerMode.isOn(power) {
            return false
        }
        guard let expected = macInput(display.uuid) else { return true }
        guard let current = try? ddc.read(vcp: VCPCode.inputSource.rawValue, for: display.id).current else {
            return true
        }
        return current & 0xFF == expected & 0xFF
    }
}
