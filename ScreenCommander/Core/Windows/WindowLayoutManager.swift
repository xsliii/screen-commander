import CoreGraphics
import Foundation

/// Pure logic: window selection per display, matching, frame translation. No AX.
public enum WindowLayoutPlanner {
    public struct Move: Sendable {
        public var saved: SavedWindow
        public var live: LiveWindow
        public var target: CGRect
    }

    /// Windows that belong to `bounds`: largest overlap among `allBounds` (if given, ties -> center),
    /// otherwise center on `bounds` or at least half of the window area on it.
    public static func select(_ windows: [SavedWindow], on bounds: CGRect, allBounds: [CGRect] = []) -> [SavedWindow] {
        windows.filter { belongs($0.frame, to: bounds, allBounds: allBounds) }
    }

    static func belongs(_ frame: CGRect, to bounds: CGRect, allBounds: [CGRect]) -> Bool {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let own = area(frame.intersection(bounds))
        guard own > 0 else { return false }
        let others = allBounds.filter { $0 != bounds }
        if !others.isEmpty {
            let best = others.map { area(frame.intersection($0)) }.max() ?? 0
            if own != best { return own > best }
            return bounds.contains(center)
        }
        return bounds.contains(center) || own >= area(frame) / 2
    }

    /// Saved -> live pairs. Passes: window ID (same pid), pid + title, pid + index, bundle ID + title
    /// (app relaunched since the snapshot). Each live window is used once.
    public static func match(_ saved: [SavedWindow], live: [LiveWindow]) -> (pairs: [(SavedWindow, LiveWindow)], missing: [SavedWindow]) {
        var used = Set<Int>()
        var result: [Int: Int] = [:]  // saved index -> live index
        // Differing window IDs mean a different window (e.g. a same-titled one on another display).
        let unknownID: (SavedWindow, SavedWindow) -> Bool = { s, l in s.windowID == nil || l.windowID == nil }
        // Relaunch fallback only once the saved process has no windows left.
        let livePIDs = Set(live.map(\.window.pid))
        let passes: [(SavedWindow, SavedWindow) -> Bool] = [
            { s, l in s.windowID != nil && s.windowID == l.windowID && s.pid == l.pid },
            { s, l in s.pid == l.pid && !s.title.isEmpty && s.title == l.title && unknownID(s, l) },
            { s, l in s.pid == l.pid && s.index == l.index && unknownID(s, l) },
            { s, l in s.bundleID != nil && s.bundleID == l.bundleID && s.pid != l.pid && !livePIDs.contains(s.pid)
                && !s.title.isEmpty && s.title == l.title },
        ]
        for pass in passes {
            for (si, s) in saved.enumerated() where result[si] == nil {
                if let li = live.indices.first(where: { !used.contains($0) && pass(s, live[$0].window) }) {
                    result[si] = li
                    used.insert(li)
                }
            }
        }
        let pairs = saved.indices.compactMap { si in result[si].map { (saved[si], live[$0]) } }
        let missing = saved.indices.filter { result[$0] == nil }.map { saved[$0] }
        return (pairs, missing)
    }

    /// Moves `frame` from `old` to `new` display bounds (relative position scaled if the size changed),
    /// then clamps it onto `new`.
    public static func translate(_ frame: CGRect, from old: CGRect, to new: CGRect) -> CGRect {
        var origin = frame.origin
        if old.size == new.size || old.width <= 0 || old.height <= 0 {
            origin.x += new.minX - old.minX
            origin.y += new.minY - old.minY
        } else {
            origin.x = new.minX + (frame.minX - old.minX) * new.width / old.width
            origin.y = new.minY + (frame.minY - old.minY) * new.height / old.height
        }
        return clamp(CGRect(origin: origin, size: frame.size), to: new)
    }

    public static func clamp(_ frame: CGRect, to bounds: CGRect) -> CGRect {
        let w = min(frame.width, bounds.width)
        let h = min(frame.height, bounds.height)
        let x = min(max(frame.minX, bounds.minX), bounds.maxX - w)
        let y = min(max(frame.minY, bounds.minY), bounds.maxY - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    public static func plan(_ snapshot: WindowLayoutSnapshot, target: CGRect, live: [LiveWindow]) -> (moves: [Move], missing: Int) {
        let (pairs, missing) = match(snapshot.windows, live: live)
        let moves = pairs.map { s, l in
            Move(saved: s, live: l, target: translate(s.frame, from: snapshot.displayBounds, to: target))
        }
        return (moves, missing.count)
    }

    /// The window sits where it should (origin within `tolerance`; size ignored, apps may snap it).
    public static func isInPlace(_ frame: CGRect?, target: CGRect, tolerance: CGFloat = 8) -> Bool {
        guard let frame else { return false }
        return abs(frame.minX - target.minX) <= tolerance && abs(frame.minY - target.minY) <= tolerance
    }

    static func area(_ r: CGRect) -> CGFloat { r.isNull || r.isEmpty ? 0 : r.width * r.height }
}

/// Captures windows of a display before a disconnect and puts them back after a connect.
/// Blocking AX work; call from a background task.
public struct WindowLayoutManager: Sendable {
    public struct Timing: Sendable {
        /// macOS moves windows itself after the reconfiguration; wait before setting frames.
        public var settle: TimeInterval = 0.5
        /// Check once after this delay and set again where macOS moved a window back.
        public var verify: TimeInterval = 1.0
        public init() {}
    }

    public let access: WindowAccessing
    public let timing: Timing

    public init(access: WindowAccessing = AXWindowAccess(), timing: Timing = Timing()) {
        self.access = access
        self.timing = timing
    }

    public func capture(displayUUID: String, bounds: CGRect, allBounds: [CGRect] = [],
                        now: Date = Date()) -> WindowLayoutSnapshot {
        let windows = WindowLayoutPlanner.select(access.listWindows().map(\.window), on: bounds, allBounds: allBounds)
        return WindowLayoutSnapshot(displayUUID: displayUUID, displayBounds: bounds, takenAt: now, windows: windows)
    }

    public func restore(_ snapshot: WindowLayoutSnapshot, targetBounds: CGRect) async -> WindowRestoreReport {
        var report = WindowRestoreReport(total: snapshot.windows.count)
        guard !snapshot.windows.isEmpty else { return report }
        await sleep(timing.settle)
        guard !Task.isCancelled else { return report }

        let (moves, missing) = WindowLayoutPlanner.plan(snapshot, target: targetBounds, live: access.listWindows())
        report.missing = missing
        var ok = moves.map { access.setFrame($0.target, for: $0.live) }

        if timing.verify > 0 {
            await sleep(timing.verify)
            guard !Task.isCancelled else { return report }
        }
        for (i, move) in moves.enumerated() {
            if WindowLayoutPlanner.isInPlace(access.currentFrame(of: move.live), target: move.target) {
                ok[i] = true
            } else {
                ok[i] = access.setFrame(move.target, for: move.live)
            }
        }
        report.moved = ok.filter { $0 }.count
        report.failed = ok.count - report.moved
        return report
    }

    private func sleep(_ seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
