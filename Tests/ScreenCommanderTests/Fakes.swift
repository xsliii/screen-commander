import CoreGraphics
import Foundation
@testable import ScreenCommanderCore

func makeDisplay(_ id: CGDirectDisplayID, uuid: String? = nil, enabled: Bool = true, main: Bool = false,
                 origin: CGPoint = .zero, size: CGSize = CGSize(width: 2560, height: 1440)) -> DisplayInfo {
    DisplayInfo(id: id, uuid: uuid ?? "UUID-\(id)", name: "D\(id)", isMain: main, isEnabled: enabled,
                isBuiltin: false, bounds: CGRect(origin: origin, size: size), vendor: 1, model: 2, serial: id)
}

/// Simulated WindowServer: enable/disable, origins, main = display at (0,0).
final class FakeWorld: DisplaySystem, DisplayEnableApplying, DisplayOriginApplying, @unchecked Sendable {
    struct Entry {
        var info: DisplayInfo
        var enabled: Bool
    }

    private let lock = NSLock()
    private var entries: [Entry]
    /// Number of `liveDisplays()` calls after an enable before the display shows up; nil = never.
    var enableLatency: Int? = 2
    /// Origin the display gets when re-enabled (macOS picks one).
    var reenableOrigin = CGPoint(x: 2560, y: 0)
    private var pendingEnable: [CGDirectDisplayID: Int] = [:]
    private(set) var enableCalls: [(Bool, CGDirectDisplayID)] = []
    private(set) var originCalls: [[ArrangementTarget]] = []
    var originError: Error?

    init(_ displays: [DisplayInfo]) {
        entries = displays.map { Entry(info: $0, enabled: $0.isEnabled) }
    }

    func liveDisplays() -> [DisplayInfo] {
        lock.withLock {
            for (id, remaining) in pendingEnable {
                if remaining <= 0 {
                    pendingEnable[id] = nil
                    setEnabledUnlocked(true, id)
                } else {
                    pendingEnable[id] = remaining - 1
                }
            }
            return entries.filter(\.enabled).map(\.info)
        }
    }

    func displayID(forUUID uuid: String) -> CGDirectDisplayID? {
        lock.withLock { entries.first { $0.info.uuid == uuid }?.info.id }
    }

    func apply(enabled: Bool, for displayID: CGDirectDisplayID) throws -> CGConfigureOption {
        lock.withLock {
            enableCalls.append((enabled, displayID))
            if enabled {
                if let latency = enableLatency { pendingEnable[displayID] = latency }
            } else {
                setEnabledUnlocked(false, displayID)
            }
        }
        return .permanently
    }

    func apply(_ targets: [ArrangementTarget]) throws {
        try lock.withLock {
            originCalls.append(targets)
            if let originError { throw originError }
            for t in targets { moveUnlocked(t.displayID, to: CGPoint(x: Int(t.x), y: Int(t.y))) }
            normalizeMainUnlocked()
        }
    }

    func info(_ id: CGDirectDisplayID) -> DisplayInfo? {
        lock.withLock { entries.first { $0.info.id == id }?.info }
    }

    private func setEnabledUnlocked(_ enabled: Bool, _ id: CGDirectDisplayID) {
        guard let i = entries.firstIndex(where: { $0.info.id == id }) else { return }
        entries[i].enabled = enabled
        if enabled {
            moveUnlocked(id, to: reenableOrigin)
        } else if entries[i].info.isMain, let other = entries.firstIndex(where: { $0.enabled }) {
            // macOS promotes another display to main at (0,0)
            moveUnlocked(entries[other].info.id, to: .zero)
        }
        normalizeMainUnlocked()
    }

    private func moveUnlocked(_ id: CGDirectDisplayID, to origin: CGPoint) {
        guard let i = entries.firstIndex(where: { $0.info.id == id }) else { return }
        let d = entries[i].info
        entries[i].info = DisplayInfo(id: d.id, uuid: d.uuid, name: d.name, isMain: d.isMain, isEnabled: true,
                                      isBuiltin: false, bounds: CGRect(origin: origin, size: d.bounds.size),
                                      vendor: d.vendor, model: d.model, serial: d.serial)
    }

    private func normalizeMainUnlocked() {
        for i in entries.indices {
            let d = entries[i].info
            let main = entries[i].enabled && d.bounds.origin == .zero
            entries[i].info = DisplayInfo(id: d.id, uuid: d.uuid, name: d.name, isMain: main,
                                          isEnabled: entries[i].enabled, isBuiltin: false, bounds: d.bounds,
                                          vendor: d.vendor, model: d.model, serial: d.serial)
        }
    }
}

/// DDC fake keyed by display ID.
final class FakeDDC: DDCControlling, @unchecked Sendable {
    private let lock = NSLock()
    var values: [CGDirectDisplayID: [UInt8: UInt16]] = [:]
    var failingDisplays: Set<CGDirectDisplayID> = []
    private(set) var writes: [(UInt8, UInt16, CGDirectDisplayID)] = []
    private(set) var reads = 0

    func read(vcp: UInt8, for displayID: CGDirectDisplayID) throws -> (current: UInt16, max: UInt16) {
        try lock.withLock {
            reads += 1
            if failingDisplays.contains(displayID) { throw DDCError.timeout }
            guard let v = values[displayID]?[vcp] else { throw DDCError.noService(displayID) }
            return (v, 100)
        }
    }

    func write(vcp: UInt8, value: UInt16, for displayID: CGDirectDisplayID) throws {
        try lock.withLock {
            if failingDisplays.contains(displayID) { throw DDCError.timeout }
            writes.append((vcp, value, displayID))
            values[displayID, default: [:]][vcp] = value
        }
    }
}
