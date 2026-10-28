import CoreGraphics
import Foundation

public struct DisplayMode: Sendable, Hashable, Codable, Identifiable {
    /// `CGDisplayModeGetIODisplayModeID`; stable per display while connected.
    public let modeID: Int32
    /// Size in points.
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshRate: Double

    public init(modeID: Int32, width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refreshRate: Double) {
        self.modeID = modeID
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
    }

    public var id: Int32 { modeID }
    public var isHiDPI: Bool { pixelWidth > width }
    public var roundedRefresh: Int { Int(refreshRate.rounded()) }

    /// e.g. "2560 × 1440 @ 100 Hz" / "1280 × 720 @ 60 Hz (HiDPI)"
    public var label: String {
        var s = "\(width) × \(height)"
        if refreshRate > 0 { s += " @ \(roundedRefresh) Hz" }
        if isHiDPI { s += " (HiDPI)" }
        return s
    }

    fileprivate var dedupeKey: [Int] { [width, height, pixelWidth, pixelHeight, Int((refreshRate * 100).rounded())] }
}

public enum DisplayModeError: Error, Equatable, CustomStringConvertible {
    case modeNotFound(Int32)
    case beginFailed(CGError)
    case configureFailed(CGError)
    case completeFailed(CGError)

    public var description: String {
        switch self {
        case .modeNotFound(let id): "display mode \(id) not available"
        case .beginFailed(let e): "CGBeginDisplayConfiguration failed (\(e.rawValue))"
        case .configureFailed(let e): "CGConfigureDisplayWithDisplayMode failed (\(e.rawValue))"
        case .completeFailed(let e): "CGCompleteDisplayConfiguration failed (\(e.rawValue))"
        }
    }
}

public enum DisplayModes {
    /// Desktop-usable modes incl. HiDPI variants, deduplicated, sorted largest/fastest first.
    public static func available(for displayID: CGDirectDisplayID) -> [DisplayMode] {
        normalize(cgModes(for: displayID).filter { $0.isUsableForDesktopGUI() }.map(DisplayMode.init(cg:)))
    }

    public static func current(for displayID: CGDirectDisplayID) -> DisplayMode? {
        CGDisplayCopyDisplayMode(displayID).map(DisplayMode.init(cg:))
    }

    public static func set(_ mode: DisplayMode, for displayID: CGDirectDisplayID,
                           option: CGConfigureOption = .permanently) throws {
        let all = cgModes(for: displayID)
        guard let target = all.first(where: { $0.ioDisplayModeID == mode.modeID })
            ?? all.first(where: { DisplayMode(cg: $0).dedupeKey == mode.dedupeKey })
        else { throw DisplayModeError.modeNotFound(mode.modeID) }

        var config: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&config)
        guard begin == .success, let config else { throw DisplayModeError.beginFailed(begin) }
        let configured = CGConfigureDisplayWithDisplayMode(config, displayID, target, nil)
        guard configured == .success else {
            CGCancelDisplayConfiguration(config)
            throw DisplayModeError.configureFailed(configured)
        }
        let done = CGCompleteDisplayConfiguration(config, option)
        guard done == .success else { throw DisplayModeError.completeFailed(done) }
    }

    static func normalize(_ modes: [DisplayMode]) -> [DisplayMode] {
        var seen = Set<[Int]>()
        let unique = modes.filter { seen.insert($0.dedupeKey).inserted }
        return unique.sorted {
            if $0.width != $1.width { return $0.width > $1.width }
            if $0.height != $1.height { return $0.height > $1.height }
            if $0.isHiDPI != $1.isHiDPI { return !$0.isHiDPI }
            return $0.refreshRate > $1.refreshRate
        }
    }

    private static func cgModes(for displayID: CGDirectDisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        return (CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode]) ?? []
    }
}

extension DisplayMode {
    init(cg: CGDisplayMode) {
        self.init(modeID: cg.ioDisplayModeID, width: cg.width, height: cg.height,
                  pixelWidth: cg.pixelWidth, pixelHeight: cg.pixelHeight, refreshRate: cg.refreshRate)
    }
}
