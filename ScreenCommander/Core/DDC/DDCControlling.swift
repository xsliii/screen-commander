import CoreGraphics

/// DDC/CI access to VCP features of an external display.
public protocol DDCControlling: Sendable {
    func read(vcp: UInt8, for displayID: CGDirectDisplayID) throws -> (current: UInt16, max: UInt16)
    func write(vcp: UInt8, value: UInt16, for displayID: CGDirectDisplayID) throws
}
