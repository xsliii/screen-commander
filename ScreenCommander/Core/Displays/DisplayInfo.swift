import CoreGraphics

/// Snapshot of a display as seen by macOS.
public struct DisplayInfo: Sendable, Hashable, Identifiable {
    public let id: CGDirectDisplayID
    /// Stable identifier (CGDisplayCreateUUIDFromDisplayID), used for persistence.
    public let uuid: String
    public let name: String
    public let isMain: Bool
    public let isEnabled: Bool
    public let isBuiltin: Bool
    public let bounds: CGRect
    public let vendor: UInt32
    public let model: UInt32
    public let serial: UInt32
    /// Current mode; nil for displays that are disconnected in macOS.
    public let mode: DisplayMode?

    public var origin: CGPoint { bounds.origin }

    public init(
        id: CGDirectDisplayID,
        uuid: String,
        name: String,
        isMain: Bool,
        isEnabled: Bool,
        isBuiltin: Bool,
        bounds: CGRect,
        vendor: UInt32,
        model: UInt32,
        serial: UInt32,
        mode: DisplayMode? = nil
    ) {
        self.id = id
        self.uuid = uuid
        self.name = name
        self.isMain = isMain
        self.isEnabled = isEnabled
        self.isBuiltin = isBuiltin
        self.bounds = bounds
        self.vendor = vendor
        self.model = model
        self.serial = serial
        self.mode = mode
    }
}
