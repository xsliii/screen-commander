import Foundation

/// MCCS VCP feature codes used by the app.
public enum VCPCode: UInt8, Sendable, CaseIterable {
    case brightness = 0x10
    case contrast = 0x12
    case inputSource = 0x60
    case volume = 0x62
    case audioMute = 0x8D
    case powerMode = 0xD6

    public var name: String {
        switch self {
        case .brightness: "brightness"
        case .contrast: "contrast"
        case .inputSource: "input source"
        case .volume: "volume"
        case .audioMute: "audio mute"
        case .powerMode: "power mode"
        }
    }

    /// Codes whose writes can make the display unusable for this Mac.
    public var isDisruptive: Bool { self == .inputSource || self == .powerMode }

    /// Continuous controls are clamped to the reported maximum. Input source is never clamped:
    /// monitors misreport its max (XL2750 reports 0x11 but accepts HDMI2 = 0x12).
    public func clamp(_ value: UInt16, max: UInt16?) -> UInt16 {
        guard self != .inputSource, self != .powerMode, let max, max > 0 else { return value }
        return Swift.min(value, max)
    }
}

/// MCCS input source values for VCP 0x60.
public enum InputSource: UInt16, Sendable, CaseIterable {
    case vga1 = 0x01
    case vga2 = 0x02
    case dvi1 = 0x03
    case dvi2 = 0x04
    case composite1 = 0x05
    case composite2 = 0x06
    case sVideo1 = 0x07
    case sVideo2 = 0x08
    case tuner1 = 0x09
    case tuner2 = 0x0A
    case tuner3 = 0x0B
    case component1 = 0x0C
    case component2 = 0x0D
    case component3 = 0x0E
    case displayPort1 = 0x0F
    case displayPort2 = 0x10
    case hdmi1 = 0x11
    case hdmi2 = 0x12
    /// Non-standard but common (Dell, LG).
    case usbC = 0x1B

    /// Many monitors put vendor bits in the high byte; only the low byte is the MCCS value.
    public init?(vcpValue: UInt16) {
        self.init(rawValue: vcpValue & 0xFF)
    }

    public var name: String {
        switch self {
        case .vga1: "VGA 1"
        case .vga2: "VGA 2"
        case .dvi1: "DVI 1"
        case .dvi2: "DVI 2"
        case .composite1: "Composite 1"
        case .composite2: "Composite 2"
        case .sVideo1: "S-Video 1"
        case .sVideo2: "S-Video 2"
        case .tuner1: "Tuner 1"
        case .tuner2: "Tuner 2"
        case .tuner3: "Tuner 3"
        case .component1: "Component 1"
        case .component2: "Component 2"
        case .component3: "Component 3"
        case .displayPort1: "DisplayPort 1"
        case .displayPort2: "DisplayPort 2"
        case .hdmi1: "HDMI 1"
        case .hdmi2: "HDMI 2"
        case .usbC: "USB-C"
        }
    }

    /// Human readable label for any raw 0x60 value.
    /// Short label for menus, e.g. "DP 1", "DVI", "HDMI 2"; unknown values as hex.
    public static func label(_ vcpValue: UInt16) -> String {
        guard let source = InputSource(vcpValue: vcpValue) else { return String(format: "0x%02X", vcpValue & 0xFF) }
        switch source {
        case .displayPort1: return "DisplayPort"
        case .displayPort2: return "DisplayPort 2"
        case .dvi1: return "DVI"
        default: return source.name
        }
    }

    public static func describe(_ vcpValue: UInt16) -> String {
        if let source = InputSource(vcpValue: vcpValue) { return source.name }
        return String(format: "unknown (0x%04X)", vcpValue)
    }
}

/// MCCS power mode values (VCP 0xD6).
public enum PowerMode {
    public static let on: UInt16 = 0x01
    /// 2 = standby, 3 = suspend, 4 = off (DPM), 5 = off (power button)
    public static func isOn(_ value: UInt16) -> Bool { value & 0xFF == on }
    /// Switched off with the power button (XL2750 reports 5); 2-4 are DPM standby states.
    public static func isPowerButtonOff(_ value: UInt16) -> Bool { value & 0xFF == 0x05 }
}
