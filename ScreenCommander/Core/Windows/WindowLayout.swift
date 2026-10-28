import CoreGraphics
import Foundation

/// One window as captured before a disconnect. Frames are global, top-left origin (CGDisplayBounds / AX space).
public struct SavedWindow: Codable, Sendable, Equatable {
    public var pid: Int32
    public var bundleID: String?
    /// Stable while the window exists (also across a relaunch of this app); nil if unresolvable.
    public var windowID: CGWindowID?
    public var title: String
    public var frame: CGRect
    /// Position in the app's AX window list (fallback match only; z-order dependent).
    public var index: Int

    public init(pid: Int32, bundleID: String? = nil, windowID: CGWindowID? = nil, title: String = "",
                frame: CGRect, index: Int = 0) {
        self.pid = pid
        self.bundleID = bundleID
        self.windowID = windowID
        self.title = title
        self.frame = frame
        self.index = index
    }
}

public struct WindowLayoutSnapshot: Codable, Sendable, Equatable {
    public var displayUUID: String
    public var displayBounds: CGRect
    public var takenAt: Date
    public var windows: [SavedWindow]

    public init(displayUUID: String, displayBounds: CGRect, takenAt: Date = Date(), windows: [SavedWindow]) {
        self.displayUUID = displayUUID
        self.displayBounds = displayBounds
        self.takenAt = takenAt
        self.windows = windows
    }
}

public struct WindowRestoreReport: Sendable, Equatable {
    public var total: Int
    public var moved: Int
    /// Saved windows without a live counterpart (closed, app quit).
    public var missing: Int
    /// Matched, but setting the frame failed (also after the retry).
    public var failed: Int

    public init(total: Int = 0, moved: Int = 0, missing: Int = 0, failed: Int = 0) {
        self.total = total
        self.moved = moved
        self.missing = missing
        self.failed = failed
    }
}

/// Snapshots per display UUID, taken right before a disconnect and consumed by the next restore.
public struct WindowLayoutStore: Sendable, Equatable {
    public private(set) var snapshots: [String: WindowLayoutSnapshot] = [:]

    public init() {}

    public mutating func save(_ snapshot: WindowLayoutSnapshot) { snapshots[snapshot.displayUUID] = snapshot }

    /// Removes and returns the snapshot; `persisted` is the fallback (e.g. after an app relaunch).
    public mutating func take(_ uuid: String, persisted: WindowLayoutSnapshot? = nil) -> WindowLayoutSnapshot? {
        snapshots.removeValue(forKey: uuid) ?? persisted
    }

    public mutating func discard(_ uuid: String) { snapshots[uuid] = nil }

    public var counts: [String: Int] { snapshots.mapValues(\.windows.count) }
}
