import AppKit
import CoreGraphics
import Foundation

/// Enumerates displays known to WindowServer.
public final class DisplayRegistry: @unchecked Sendable {
    private let lock = NSLock()
    /// Last known name per UUID, so displays keep their name when disconnected.
    private var nameCache: [String: String] = [:]

    public init() {}

    public static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        displayIDs(CGGetOnlineDisplayList)
    }

    public static func activeDisplayIDs() -> [CGDirectDisplayID] {
        displayIDs(CGGetActiveDisplayList)
    }

    /// Online displays; `isEnabled` means "connected in macOS". Sleeping displays are online but not
    /// active (the active list is empty during display sleep), so activity must not decide this.
    /// Displays disabled via SkyLight leave the online list.
    public func listDisplays() -> [DisplayInfo] {
        let online = Self.onlineDisplayIDs()
        let active = Set(Self.activeDisplayIDs())
        // Active-but-not-online should not happen; include defensively.
        let ids = online + active.subtracting(online).sorted()
        return ids.map { info(for: $0, isEnabled: true) }
    }

    /// True while every online display is asleep (display sleep / system sleep).
    public static func displaysAsleep() -> Bool {
        let online = onlineDisplayIDs()
        return !online.isEmpty && online.allSatisfy { CGDisplayIsAsleep($0) != 0 }
    }

    public func info(for id: CGDirectDisplayID, isEnabled: Bool) -> DisplayInfo {
        let uuid = Self.uuidString(for: id) ?? ""
        return DisplayInfo(
            id: id,
            uuid: uuid,
            name: name(for: id, uuid: uuid),
            isMain: CGDisplayIsMain(id) != 0,
            isEnabled: isEnabled,
            isBuiltin: CGDisplayIsBuiltin(id) != 0,
            bounds: CGDisplayBounds(id),
            vendor: CGDisplayVendorNumber(id),
            model: CGDisplayModelNumber(id),
            serial: CGDisplaySerialNumber(id),
            mode: isEnabled ? DisplayModes.current(for: id) : nil
        )
    }

    public static func uuidString(for id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// Resolves a UUID to a display ID, also for displays that are currently not online.
    public static func displayID(forUUID string: String) -> CGDirectDisplayID? {
        guard let uuid = CFUUIDCreateFromString(nil, string as CFString) else { return nil }
        let id = CGDisplayGetDisplayIDFromUUID(uuid)
        return id == 0 ? nil : id
    }

    private func name(for id: CGDirectDisplayID, uuid: String) -> String {
        let resolved = CoreDisplayBridge.productName(for: id) ?? Self.screenName(for: id)
        lock.lock()
        defer { lock.unlock() }
        if let resolved, !uuid.isEmpty { nameCache[uuid] = resolved }
        return resolved ?? nameCache[uuid] ?? "Display \(id)"
    }

    private static func screenName(for id: CGDirectDisplayID) -> String? {
        let lookup = {
            MainActor.assumeIsolated {
                NSScreen.screens.first {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
                }?.localizedName
            }
        }
        return Thread.isMainThread ? lookup() : nil
    }

    private static func displayIDs(
        _ fn: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
    ) -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard fn(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard fn(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }
}

/// Closure wrapper around CGDisplayRegisterReconfigurationCallback.
/// Callbacks are delivered on the main run loop; keep the observer alive while needed.
public final class DisplayReconfigurationObserver: @unchecked Sendable {
    public typealias Handler = @Sendable (CGDirectDisplayID, CGDisplayChangeSummaryFlags) -> Void

    private let handler: Handler
    private var registered = false
    private let lock = NSLock()

    public init(handler: @escaping Handler) {
        self.handler = handler
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        registered = CGDisplayRegisterReconfigurationCallback(Self.callback, userInfo) == .success
    }

    deinit { invalidate() }

    public func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        guard registered else { return }
        CGDisplayRemoveReconfigurationCallback(Self.callback, Unmanaged.passUnretained(self).toOpaque())
        registered = false
    }

    private static let callback: CGDisplayReconfigurationCallBack = { id, flags, userInfo in
        guard let userInfo else { return }
        Unmanaged<DisplayReconfigurationObserver>.fromOpaque(userInfo).takeUnretainedValue().handler(id, flags)
    }
}

extension CGDisplayChangeSummaryFlags {
    /// Compact textual form for logs.
    public var debugNames: String {
        let names: [(CGDisplayChangeSummaryFlags, String)] = [
            (.beginConfigurationFlag, "begin"), (.movedFlag, "moved"), (.setMainFlag, "setMain"),
            (.setModeFlag, "setMode"), (.addFlag, "add"), (.removeFlag, "remove"),
            (.enabledFlag, "enabled"), (.disabledFlag, "disabled"), (.mirrorFlag, "mirror"),
            (.unMirrorFlag, "unmirror"), (.desktopShapeChangedFlag, "shape"),
        ]
        let parts = names.filter { contains($0.0) }.map(\.1)
        return parts.isEmpty ? "none" : parts.joined(separator: ",")
    }
}
