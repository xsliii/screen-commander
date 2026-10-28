import CoreGraphics
import XCTest
@testable import ScreenCommanderCore

final class DisplayControllerTests: XCTestCase {
    private var world: FakeWorld!
    private var store: InMemorySettingsStore!
    private var ddc: FakeDDC!

    override func setUp() {
        world = FakeWorld([makeDisplay(5, uuid: "Z", main: true),
                           makeDisplay(3, uuid: "D", origin: CGPoint(x: 2560, y: -200))])
        var settings = AppSettings(displayPreferences: ["Z": DisplayPreferences(macInput: 0x0F)])
        settings.reconnectAllOnLaunch = true
        store = InMemorySettingsStore(settings)
        ddc = FakeDDC()
        ddc.values[5] = [0x60: 0x0F]
    }

    private func makeController(timeout: TimeInterval = 0.5) -> DisplayController {
        let checker = DDCInputVisibilityChecker(ddc: ddc) { [store] in store!.load().macInput(for: $0) }
        let world = world!
        let toggler = DisplayToggler(listProvider: { world.liveDisplays() }, applier: world, visibility: checker)
        var timing = DisplayController.Timing()
        timing.connectTimeout = timeout
        timing.pollInterval = 0.01
        timing.settleDelay = 0
        return DisplayController(system: world, toggler: toggler, originApplier: world, settings: store,
                                 ddc: ddc, timing: timing)
    }

    func testDisconnectPersistsAndListsDisconnected() async throws {
        let c = makeController()
        let record = try await c.disconnect(uuid: "Z")
        XCTAssertEqual(record.lastDisplayID, 5)
        XCTAssertEqual(record.arrangement.mainUUID, "Z")
        XCTAssertNotNil(store.load().disconnectedDisplays["Z"])

        let list = await c.displays()
        XCTAssertEqual(list.count, 2)
        let z = list.first { $0.uuid == "Z" }
        XCTAssertEqual(z?.isEnabled, false)
        XCTAssertEqual(z?.name, "D5")
        XCTAssertEqual(list.first { $0.uuid == "D" }?.isMain, true)
    }

    func testRefusedDisconnectRollsBackPersistence() async {
        let c = makeController()
        ddc.values[5] = [0x60: 0x11]  // ZOWIE shows the PC
        do {
            try await c.disconnect(uuid: "D")
            XCTFail("expected refusal")
        } catch {
            XCTAssertEqual(error as? DisplayToggleError, .noVisibleDisplayRemaining(3))
        }
        XCTAssertTrue(store.load().disconnectedDisplays.isEmpty)
        XCTAssertTrue(world.enableCalls.isEmpty)
    }

    func testConnectRestoresArrangementSwitchesInputAndClearsPersistence() async throws {
        let c = makeController()
        try await c.disconnect(uuid: "Z")
        ddc.values[5] = [0x60: 0x11]  // monitor auto-switched to HDMI1 without DP signal

        let report = try await c.connect(uuid: "Z")
        XCTAssertFalse(report.alreadyConnected)
        XCTAssertEqual(report.displayID, 5)
        XCTAssertTrue(report.inputSwitched)
        XCTAssertEqual(report.arrangement, .restored(2))
        XCTAssertEqual(ddc.writes.last?.0, 0x60)
        XCTAssertEqual(ddc.writes.last?.1, 0x0F)
        XCTAssertEqual(world.info(5)?.isMain, true)
        XCTAssertEqual(world.info(5)?.bounds.origin, .zero)
        XCTAssertEqual(world.info(3)?.bounds.origin, CGPoint(x: 2560, y: -200))
        XCTAssertTrue(store.load().disconnectedDisplays.isEmpty)
    }

    func testConnectWithoutInputSwitch() async throws {
        let c = makeController()
        try await c.disconnect(uuid: "Z")
        ddc.values[5] = [0x60: 0x11]
        let report = try await c.connect(uuid: "Z", switchToMacInput: false)
        XCTAssertFalse(report.inputSwitched)
        XCTAssertTrue(ddc.writes.isEmpty)
    }

    func testConnectSkipsInputWriteWhenAlreadyOnMac() async throws {
        let c = makeController()
        try await c.disconnect(uuid: "Z")
        let report = try await c.connect(uuid: "Z")
        XCTAssertFalse(report.inputSwitched)
        XCTAssertTrue(ddc.writes.isEmpty)
    }

    func testInputSwitchFailureIsWarningOnly() async throws {
        let c = makeController()
        try await c.disconnect(uuid: "Z")
        ddc.failingDisplays = [5]
        let report = try await c.connect(uuid: "Z")
        XCTAssertFalse(report.inputSwitched)
        XCTAssertFalse(report.warnings.isEmpty)
        XCTAssertTrue(store.load().disconnectedDisplays.isEmpty)
    }

    func testConnectTimeoutKeepsPersistence() async throws {
        let c = makeController(timeout: 0.1)
        try await c.disconnect(uuid: "D")
        world.enableLatency = nil
        do {
            try await c.connect(uuid: "D")
            XCTFail("expected timeout")
        } catch {
            XCTAssertEqual(error as? DisplayControllerError, .connectTimeout("D"))
        }
        XCTAssertNotNil(store.load().disconnectedDisplays["D"])
    }

    func testConnectAlreadyConnectedClearsRecord() async throws {
        let c = makeController()
        store.update {
            $0.disconnectedDisplays["D"] = DisconnectedDisplayRecord(
                display: makeDisplay(3, uuid: "D"), arrangement: DisplayArrangementSnapshot(entries: [], mainUUID: nil))
        }
        let report = try await c.connect(uuid: "D")
        XCTAssertTrue(report.alreadyConnected)
        XCTAssertTrue(store.load().disconnectedDisplays.isEmpty)
        XCTAssertTrue(world.enableCalls.isEmpty)
    }

    func testReconnectAll() async throws {
        let c = makeController()
        try await c.disconnect(uuid: "D")
        let results = await c.reconnectAll()
        XCTAssertEqual(results.count, 1)
        if case .failure(let e) = results["D"] { XCTFail("\(e)") }
        XCTAssertTrue(store.load().disconnectedDisplays.isEmpty)
        XCTAssertEqual(world.liveDisplays().count, 2)
    }

    func testDisconnectUnknownAndTwice() async throws {
        let c = makeController()
        do {
            try await c.disconnect(uuid: "nope")
            XCTFail()
        } catch {
            XCTAssertEqual(error as? DisplayControllerError, .unknownDisplay("nope"))
        }
        try await c.disconnect(uuid: "D")
        do {
            try await c.disconnect(uuid: "D")
            XCTFail()
        } catch {
            XCTAssertEqual(error as? DisplayControllerError, .alreadyDisconnected("D"))
        }
    }

    func testOperationsAreSerialized() async throws {
        let c = makeController()
        try await c.disconnect(uuid: "D")
        async let a = c.connect(uuid: "D")
        async let b = c.connect(uuid: "D")
        let (ra, rb) = try await (a, b)
        XCTAssertNotEqual(ra.alreadyConnected, rb.alreadyConnected, "second call sees the result of the first")
        XCTAssertEqual(world.enableCalls.filter { $0.0 }.count, 1)
    }
}
