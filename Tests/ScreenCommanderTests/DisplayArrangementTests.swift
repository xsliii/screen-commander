import CoreGraphics
import XCTest
@testable import ScreenCommanderCore

private final class RecordingOriginApplier: DisplayOriginApplying, @unchecked Sendable {
    var calls: [[ArrangementTarget]] = []
    var error: Error?
    func apply(_ targets: [ArrangementTarget]) throws {
        calls.append(targets)
        if let error { throw error }
    }
}

final class DisplayArrangementTests: XCTestCase {
    private let zowie = makeDisplay(5, uuid: "Z", main: true, origin: .zero)
    private let dell = makeDisplay(3, uuid: "D", origin: CGPoint(x: 2560, y: -200))

    func testCaptureStoresEnabledOriginsAndMain() {
        let snap = DisplayArrangement.capture([zowie, dell, makeDisplay(9, uuid: "X", enabled: false)])
        XCTAssertEqual(snap.mainUUID, "Z")
        XCTAssertEqual(snap.entries.map(\.uuid), ["Z", "D"])
        XCTAssertEqual(snap.entry(for: "D")?.x, 2560)
        XCTAssertEqual(snap.entry(for: "D")?.y, -200)
    }

    func testPlanUnchangedWhenLayoutMatches() {
        let snap = DisplayArrangement.capture([zowie, dell])
        XCTAssertEqual(DisplayArrangement.plan(restoring: snap, current: [zowie, dell]), .unchanged)
    }

    func testPlanRestoresMainAfterReenable() {
        let snap = DisplayArrangement.capture([zowie, dell])
        // After re-enable macOS made DELL main and put ZOWIE to the right.
        let current = [makeDisplay(3, uuid: "D", main: true, origin: .zero),
                       makeDisplay(5, uuid: "Z", origin: CGPoint(x: 2560, y: 0))]
        XCTAssertEqual(DisplayArrangement.plan(restoring: snap, current: current), .apply([
            ArrangementTarget(displayID: 5, x: 0, y: 0),
            ArrangementTarget(displayID: 3, x: 2560, y: -200),
        ]))
    }

    func testPlanUsesCurrentIDsByUUID() {
        let snap = DisplayArrangement.capture([zowie, dell])
        let current = [makeDisplay(7, uuid: "Z", origin: CGPoint(x: -2560, y: 0)), makeDisplay(3, uuid: "D", main: true)]
        guard case .apply(let targets) = DisplayArrangement.plan(restoring: snap, current: current) else {
            return XCTFail("expected apply")
        }
        XCTAssertEqual(targets.first, ArrangementTarget(displayID: 7, x: 0, y: 0))
    }

    func testPlanSkipsWhenPreviousMainMissing() {
        let snap = DisplayArrangement.capture([zowie, dell])
        let current = [makeDisplay(3, uuid: "D", main: true)]
        guard case .skipped = DisplayArrangement.plan(restoring: snap, current: current) else {
            return XCTFail("expected skipped")
        }
    }

    func testPlanSkipsWhenNothingMatches() {
        let snap = DisplayArrangement.capture([zowie])
        guard case .skipped = DisplayArrangement.plan(restoring: snap, current: [makeDisplay(1, uuid: "Q", main: true)]) else {
            return XCTFail("expected skipped")
        }
    }

    func testPlanIgnoresDisplaysNotInSnapshot() {
        let snap = DisplayArrangement.capture([zowie, dell])
        let current = [makeDisplay(3, uuid: "D", main: true), makeDisplay(5, uuid: "Z", origin: CGPoint(x: 2560, y: 0)),
                       makeDisplay(8, uuid: "NEW", origin: CGPoint(x: 0, y: 1440))]
        guard case .apply(let targets) = DisplayArrangement.plan(restoring: snap, current: current) else {
            return XCTFail("expected apply")
        }
        XCTAssertFalse(targets.contains { $0.displayID == 8 })
    }

    func testRestoreCallsApplierAndReportsFailure() {
        let snap = DisplayArrangement.capture([zowie, dell])
        let moved = [makeDisplay(3, uuid: "D", main: true), makeDisplay(5, uuid: "Z", origin: CGPoint(x: 2560, y: 0))]
        let applier = RecordingOriginApplier()
        XCTAssertEqual(DisplayArrangement.restore(snap, current: moved, applier: applier), .restored(2))
        XCTAssertEqual(applier.calls.count, 1)

        XCTAssertEqual(DisplayArrangement.restore(snap, current: [zowie, dell], applier: applier), .unchanged)
        XCTAssertEqual(applier.calls.count, 1)

        applier.error = ArrangementApplyError(step: "x", code: 1)
        guard case .failed = DisplayArrangement.restore(snap, current: moved, applier: applier) else {
            return XCTFail("expected failed")
        }
    }

    func testSnapshotCodableRoundtrip() throws {
        let snap = DisplayArrangement.capture([zowie, dell], now: Date(timeIntervalSince1970: 1000))
        let decoded = try JSONDecoder().decode(DisplayArrangementSnapshot.self, from: JSONEncoder().encode(snap))
        XCTAssertEqual(decoded, snap)
    }

    func testModeNormalizeDedupesAndSorts() {
        let modes = [
            DisplayMode(modeID: 1, width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60),
            DisplayMode(modeID: 2, width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60),
            DisplayMode(modeID: 3, width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 100),
            DisplayMode(modeID: 4, width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 100),
            DisplayMode(modeID: 5, width: 1280, height: 720, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60),
        ]
        let normalized = DisplayModes.normalize(modes)
        XCTAssertEqual(normalized.map(\.modeID), [3, 2, 1, 5])
        XCTAssertTrue(normalized.last!.isHiDPI)
        XCTAssertEqual(normalized.first?.label, "2560 × 1440 @ 100 Hz")
    }
}
