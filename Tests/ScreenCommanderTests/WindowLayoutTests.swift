import CoreGraphics
import XCTest
@testable import ScreenCommanderCore

/// Simulated windows; refs are identified by `windowID` (unique per fake window).
final class FakeWindowAccess: WindowAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var windows: [SavedWindow]
    /// Window IDs whose setFrame fails.
    var failing: Set<CGWindowID> = []
    /// Window IDs that macOS "moves back" once after the first setFrame (settle race).
    var bounceOnce: Set<CGWindowID> = []
    private(set) var setCalls: [(CGWindowID, CGRect)] = []

    init(_ windows: [SavedWindow]) { self.windows = windows }

    func listWindows() -> [LiveWindow] { lock.withLock { windows.map { LiveWindow(window: $0) } } }

    func setFrame(_ frame: CGRect, for window: LiveWindow) -> Bool {
        lock.withLock {
            guard let id = window.window.windowID, let i = windows.firstIndex(where: { $0.windowID == id }) else {
                return false
            }
            setCalls.append((id, frame))
            if failing.contains(id) { return false }
            if bounceOnce.remove(id) != nil { return true }  // accepted, but frame stays
            windows[i].frame = frame
            return true
        }
    }

    func currentFrame(of window: LiveWindow) -> CGRect? {
        lock.withLock { windows.first { $0.windowID == window.window.windowID }?.frame }
    }

    func frame(_ id: CGWindowID) -> CGRect? { lock.withLock { windows.first { $0.windowID == id }?.frame } }
}

private let zowie = CGRect(x: 0, y: 0, width: 2560, height: 1440)
private let dell = CGRect(x: 2560, y: 0, width: 2560, height: 1440)

private func win(_ id: CGWindowID?, pid: Int32 = 100, title: String = "", _ frame: CGRect, index: Int = 0,
                 bundle: String? = "app.\(100)") -> SavedWindow {
    SavedWindow(pid: pid, bundleID: bundle, windowID: id, title: title, frame: frame, index: index)
}

final class WindowLayoutTests: XCTestCase {
    // MARK: Selection

    func testSelectByCenterAndLargestShare() {
        let a = win(1, CGRect(x: 100, y: 100, width: 800, height: 600))           // fully on ZOWIE
        let b = win(2, CGRect(x: 2400, y: 100, width: 800, height: 600))          // 160 on ZOWIE, 640 on DELL
        let c = win(3, CGRect(x: 2000, y: 100, width: 800, height: 600))          // 560 on ZOWIE
        let d = win(4, CGRect(x: 3000, y: 100, width: 800, height: 600))          // DELL only
        let windows = [a, b, c, d]
        XCTAssertEqual(WindowLayoutPlanner.select(windows, on: zowie).map(\.windowID), [1, 3])
        XCTAssertEqual(WindowLayoutPlanner.select(windows, on: zowie, allBounds: [zowie, dell]).map(\.windowID), [1, 3])
        XCTAssertEqual(WindowLayoutPlanner.select(windows, on: dell, allBounds: [zowie, dell]).map(\.windowID), [2, 4])
    }

    func testSelectTieUsesCenter() {
        let half = win(1, CGRect(x: 2160, y: 0, width: 800, height: 400))  // 400 each side, center at x 2560
        XCTAssertEqual(WindowLayoutPlanner.select([half], on: dell, allBounds: [zowie, dell]).count, 1)
        XCTAssertEqual(WindowLayoutPlanner.select([half], on: zowie, allBounds: [zowie, dell]).count, 0)
    }

    // MARK: Matching

    func testMatchPrefersWindowIDThenTitleThenIndex() {
        let saved = [
            win(10, title: "Doc A", zowie, index: 0),
            win(nil, title: "Doc B", zowie, index: 1),
            win(nil, title: "", zowie, index: 2),
            win(nil, pid: 200, title: "Gone", zowie, index: 0),
        ]
        let live = [
            LiveWindow(window: win(11, title: "Doc B", dell, index: 0)),
            LiveWindow(window: win(10, title: "Renamed", dell, index: 1)),
            LiveWindow(window: win(12, title: "", dell, index: 2)),
        ]
        let (pairs, missing) = WindowLayoutPlanner.match(saved, live: live)
        XCTAssertEqual(pairs.map(\.1.window.windowID), [10, 11, 12])
        XCTAssertEqual(missing.map(\.title), ["Gone"])
    }

    func testMatchDoesNotUseIndexForDifferentWindowIDs() {
        let saved = [win(10, title: "", zowie, index: 0)]
        let live = [LiveWindow(window: win(99, title: "", dell, index: 0))]
        XCTAssertTrue(WindowLayoutPlanner.match(saved, live: live).pairs.isEmpty)
    }

    func testMatchByBundleAndTitleAfterAppRelaunch() {
        let saved = [win(10, pid: 100, title: "Inbox", zowie, bundle: "com.mail")]
        let live = [LiveWindow(window: win(55, pid: 300, title: "Inbox", dell, bundle: "com.mail"))]
        XCTAssertEqual(WindowLayoutPlanner.match(saved, live: live).pairs.count, 1)
    }

    func testMatchByTitleIgnoresDifferentWindowIDs() {
        let saved = [win(101, title: "chris — -zsh — 80×24", zowie)]
        let live = [LiveWindow(window: win(202, title: "chris — -zsh — 80×24", dell))]
        let (pairs, missing) = WindowLayoutPlanner.match(saved, live: live)
        XCTAssertTrue(pairs.isEmpty)
        XCTAssertEqual(missing.count, 1)
    }

    func testRelaunchFallbackSkippedWhileSavedProcessRuns() {
        let saved = [win(10, pid: 100, title: "Inbox", zowie, bundle: "com.mail")]
        let live = [
            LiveWindow(window: win(11, pid: 100, title: "Other", dell, index: 1, bundle: "com.mail")),
            LiveWindow(window: win(55, pid: 300, title: "Inbox", dell, bundle: "com.mail")),
        ]
        XCTAssertTrue(WindowLayoutPlanner.match(saved, live: live).pairs.isEmpty)
    }

    func testEachLiveWindowUsedOnce() {
        let saved = [win(nil, title: "Same", zowie, index: 0), win(nil, title: "Same", zowie, index: 1)]
        let live = [LiveWindow(window: win(1, title: "Same", dell, index: 0))]
        let (pairs, missing) = WindowLayoutPlanner.match(saved, live: live)
        XCTAssertEqual(pairs.count, 1)
        XCTAssertEqual(missing.count, 1)
    }

    // MARK: Frames

    func testTranslateSameSizeMovesByOriginDelta() {
        let f = CGRect(x: 100, y: 50, width: 800, height: 600)
        XCTAssertEqual(WindowLayoutPlanner.translate(f, from: zowie, to: zowie), f)
        let moved = CGRect(x: -2560, y: 0, width: 2560, height: 1440)
        XCTAssertEqual(WindowLayoutPlanner.translate(f, from: zowie, to: moved),
                       CGRect(x: -2460, y: 50, width: 800, height: 600))
    }

    func testTranslateScalesRelativePositionAndClamps() {
        let small = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let f = CGRect(x: 1280, y: 720, width: 800, height: 600)
        XCTAssertEqual(WindowLayoutPlanner.translate(f, from: zowie, to: small),
                       CGRect(x: 480, y: 120, width: 800, height: 600))  // 640,360 clamped to fit
        let huge = CGRect(x: 0, y: 0, width: 3000, height: 2000)
        XCTAssertEqual(WindowLayoutPlanner.translate(huge, from: zowie, to: zowie), zowie)
    }

    func testClampKeepsWindowOnDisplay() {
        XCTAssertEqual(WindowLayoutPlanner.clamp(CGRect(x: -50, y: 1400, width: 500, height: 300), to: zowie),
                       CGRect(x: 0, y: 1140, width: 500, height: 300))
    }

    // MARK: Store / Codable

    func testStoreTakeConsumesAndFallsBackToPersisted() {
        var store = WindowLayoutStore()
        let mem = WindowLayoutSnapshot(displayUUID: "Z", displayBounds: zowie, windows: [win(1, zowie)])
        let disk = WindowLayoutSnapshot(displayUUID: "Z", displayBounds: zowie, windows: [])
        store.save(mem)
        XCTAssertEqual(store.counts, ["Z": 1])
        XCTAssertEqual(store.take("Z", persisted: disk), mem)
        XCTAssertEqual(store.take("Z", persisted: disk), disk)
        XCTAssertNil(store.take("Z"))
        XCTAssertTrue(store.counts.isEmpty)
    }

    func testRecordWithWindowLayoutRoundtripAndLegacyDecode() throws {
        let display = makeDisplay(5, uuid: "Z", main: true)
        var record = DisconnectedDisplayRecord(display: display, arrangement: DisplayArrangement.capture([display]))
        record.windowLayout = WindowLayoutSnapshot(displayUUID: "Z", displayBounds: zowie,
                                                   takenAt: Date(timeIntervalSince1970: 10),
                                                   windows: [win(7, title: "T", zowie, index: 2)])
        let decoded = try JSONDecoder().decode(DisconnectedDisplayRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded, record)

        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as! [String: Any]
        json["windowLayout"] = nil
        let legacy = try JSONDecoder().decode(DisconnectedDisplayRecord.self,
                                              from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(legacy.windowLayout)
    }

    func testRestoreWindowsDefaultsToTrue() throws {
        XCTAssertTrue(AppSettings.default.restoreWindows)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(legacy.restoreWindows)
        var s = AppSettings()
        s.restoreWindows = false
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s)).restoreWindows)
    }

    // MARK: Manager

    private func noDelay() -> WindowLayoutManager.Timing {
        var t = WindowLayoutManager.Timing()
        t.settle = 0
        t.verify = 0
        return t
    }

    func testCaptureAndRestoreRoundtrip() async {
        let onZowie = [win(1, title: "A", CGRect(x: 100, y: 100, width: 800, height: 600)),
                       win(2, title: "B", CGRect(x: 1500, y: 700, width: 1000, height: 700), index: 1)]
        let onDell = win(3, title: "C", CGRect(x: 3000, y: 100, width: 800, height: 600), index: 2)
        let fake = FakeWindowAccess(onZowie + [onDell])
        let manager = WindowLayoutManager(access: fake, timing: noDelay())
        let snapshot = manager.capture(displayUUID: "Z", bounds: zowie, allBounds: [zowie, dell])
        XCTAssertEqual(snapshot.windows.map(\.windowID), [1, 2])

        // macOS moves the windows to the DELL; the ZOWIE comes back at the same place.
        fake.setFrame(CGRect(x: 2600, y: 30, width: 800, height: 600), for: LiveWindow(window: onZowie[0]))
        fake.setFrame(CGRect(x: 2700, y: 40, width: 1000, height: 700), for: LiveWindow(window: onZowie[1]))

        let report = await manager.restore(snapshot, targetBounds: zowie)
        XCTAssertEqual(report, WindowRestoreReport(total: 2, moved: 2, missing: 0, failed: 0))
        XCTAssertEqual(fake.frame(1), onZowie[0].frame)
        XCTAssertEqual(fake.frame(2), onZowie[1].frame)
        XCTAssertEqual(fake.frame(3), onDell.frame)
    }

    func testRestoreRetriesOnceAfterVerify() async {
        let w = win(1, title: "A", CGRect(x: 100, y: 100, width: 800, height: 600))
        let fake = FakeWindowAccess([win(1, title: "A", CGRect(x: 2600, y: 0, width: 800, height: 600))])
        fake.bounceOnce = [1]
        let snapshot = WindowLayoutSnapshot(displayUUID: "Z", displayBounds: zowie, windows: [w])
        let report = await WindowLayoutManager(access: fake, timing: noDelay()).restore(snapshot, targetBounds: zowie)
        XCTAssertEqual(report.moved, 1)
        XCTAssertEqual(fake.frame(1), w.frame)
        XCTAssertEqual(fake.setCalls.count, 2)  // accepted but bounced, then the retry after verify
    }

    func testRestoreCountsMissingAndFailed() async {
        let a = win(1, title: "A", CGRect(x: 100, y: 100, width: 800, height: 600))
        let b = win(2, title: "B", CGRect(x: 900, y: 100, width: 800, height: 600), index: 1)
        let gone = win(3, title: "C", CGRect(x: 100, y: 800, width: 800, height: 600), index: 2)
        let fake = FakeWindowAccess([a, win(2, title: "B", CGRect(x: 2700, y: 100, width: 800, height: 600), index: 1)])
        fake.failing = [2]
        let snapshot = WindowLayoutSnapshot(displayUUID: "Z", displayBounds: zowie, windows: [a, b, gone])
        let report = await WindowLayoutManager(access: fake, timing: noDelay()).restore(snapshot, targetBounds: zowie)
        XCTAssertEqual(report, WindowRestoreReport(total: 3, moved: 1, missing: 1, failed: 1))
    }

    func testRestoreToShiftedDisplayKeepsRelativePosition() async {
        let w = win(1, CGRect(x: 100, y: 100, width: 800, height: 600))
        let fake = FakeWindowAccess([w])
        let snapshot = WindowLayoutSnapshot(displayUUID: "Z", displayBounds: zowie, windows: [w])
        let shifted = CGRect(x: -2560, y: 0, width: 2560, height: 1440)
        _ = await WindowLayoutManager(access: fake, timing: noDelay()).restore(snapshot, targetBounds: shifted)
        XCTAssertEqual(fake.frame(1), CGRect(x: -2460, y: 100, width: 800, height: 600))
    }
}
