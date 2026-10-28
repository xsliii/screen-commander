import CoreGraphics

/// Enumerates displays and connects/disconnects them in macOS.
public protocol DisplayControlling: Sendable {
    func listDisplays() throws -> [DisplayInfo]
    func setEnabled(_ enabled: Bool, for displayID: CGDirectDisplayID) throws
}
