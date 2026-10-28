import CoreGraphics
import Foundation

/// Origins of all enabled displays (keyed by display UUID) plus the main display at capture time.
public struct DisplayArrangementSnapshot: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var uuid: String
        public var x: Int32
        public var y: Int32
        public var width: Int
        public var height: Int

        public init(uuid: String, x: Int32, y: Int32, width: Int, height: Int) {
            self.uuid = uuid
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    public var entries: [Entry]
    public var mainUUID: String?
    public var capturedAt: Date

    public init(entries: [Entry], mainUUID: String?, capturedAt: Date = Date()) {
        self.entries = entries
        self.mainUUID = mainUUID
        self.capturedAt = capturedAt
    }

    public func entry(for uuid: String) -> Entry? { entries.first { $0.uuid == uuid } }
}

public struct ArrangementTarget: Sendable, Equatable {
    public var displayID: CGDirectDisplayID
    public var x: Int32
    public var y: Int32

    public init(displayID: CGDirectDisplayID, x: Int32, y: Int32) {
        self.displayID = displayID
        self.x = x
        self.y = y
    }
}

public enum ArrangementRestorePlan: Sendable, Equatable {
    case unchanged
    case apply([ArrangementTarget])
    case skipped(String)
}

public enum ArrangementRestoreOutcome: Sendable, Equatable, CustomStringConvertible {
    case unchanged
    case restored(Int)
    case skipped(String)
    case failed(String)

    public var description: String {
        switch self {
        case .unchanged: "arrangement unchanged"
        case .restored(let n): "arrangement restored (\(n) displays)"
        case .skipped(let why): "arrangement not restored: \(why)"
        case .failed(let why): "arrangement restore failed: \(why)"
        }
    }
}

public protocol DisplayOriginApplying: Sendable {
    func apply(_ targets: [ArrangementTarget]) throws
}

public struct ArrangementApplyError: Error, Equatable, CustomStringConvertible {
    public let step: String
    public let code: Int32
    public var description: String { "\(step) failed (\(code))" }
}

/// Applies origins in one configuration transaction (`.permanently`). The display at (0,0) becomes main.
public struct CGDisplayOriginApplier: DisplayOriginApplying {
    public init() {}

    public func apply(_ targets: [ArrangementTarget]) throws {
        var config: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&config)
        guard begin == .success, let config else {
            throw ArrangementApplyError(step: "CGBeginDisplayConfiguration", code: begin.rawValue)
        }
        for t in targets {
            let err = CGConfigureDisplayOrigin(config, t.displayID, t.x, t.y)
            guard err == .success else {
                CGCancelDisplayConfiguration(config)
                throw ArrangementApplyError(step: "CGConfigureDisplayOrigin(\(t.displayID))", code: err.rawValue)
            }
        }
        let done = CGCompleteDisplayConfiguration(config, .permanently)
        guard done == .success else {
            throw ArrangementApplyError(step: "CGCompleteDisplayConfiguration", code: done.rawValue)
        }
    }
}

public enum DisplayArrangement {
    public static func capture(_ displays: [DisplayInfo], now: Date = Date()) -> DisplayArrangementSnapshot {
        let enabled = displays.filter { $0.isEnabled && !$0.uuid.isEmpty }
        return DisplayArrangementSnapshot(
            entries: enabled.map {
                .init(uuid: $0.uuid, x: Int32($0.bounds.origin.x), y: Int32($0.bounds.origin.y),
                      width: Int($0.bounds.width), height: Int($0.bounds.height))
            },
            mainUUID: enabled.first(where: \.isMain)?.uuid
                ?? enabled.first(where: { $0.bounds.origin == .zero })?.uuid,
            capturedAt: now
        )
    }

    /// Origins in the snapshot are relative to its main display, so they are only meaningful while that
    /// display is enabled. Displays not in the snapshot are left alone; missing ones are ignored.
    public static func plan(restoring snapshot: DisplayArrangementSnapshot,
                            current: [DisplayInfo]) -> ArrangementRestorePlan {
        let enabled = current.filter { $0.isEnabled && !$0.uuid.isEmpty }
        let pairs: [(DisplayInfo, DisplayArrangementSnapshot.Entry)] = snapshot.entries.compactMap { e in
            enabled.first { $0.uuid == e.uuid }.map { ($0, e) }
        }
        guard !pairs.isEmpty else { return .skipped("no display from the snapshot is enabled") }
        guard let mainUUID = snapshot.mainUUID else { return .skipped("snapshot has no main display") }
        guard pairs.contains(where: { $0.0.uuid == mainUUID }) else {
            return .skipped("previous main display is not enabled")
        }
        let targets = pairs.map { ArrangementTarget(displayID: $0.0.id, x: $0.1.x, y: $0.1.y) }
        let unchanged = pairs.allSatisfy { d, e in
            Int32(d.bounds.origin.x) == e.x && Int32(d.bounds.origin.y) == e.y
        }
        let mainOK = pairs.first { $0.0.uuid == mainUUID }?.0.isMain ?? false
        return unchanged && mainOK ? .unchanged : .apply(targets)
    }

    @discardableResult
    public static func restore(_ snapshot: DisplayArrangementSnapshot, current: [DisplayInfo],
                               applier: DisplayOriginApplying = CGDisplayOriginApplier()) -> ArrangementRestoreOutcome {
        switch plan(restoring: snapshot, current: current) {
        case .unchanged: return .unchanged
        case .skipped(let why): return .skipped(why)
        case .apply(let targets):
            do {
                try applier.apply(targets)
                return .restored(targets.count)
            } catch {
                return .failed("\(error)")
            }
        }
    }
}
