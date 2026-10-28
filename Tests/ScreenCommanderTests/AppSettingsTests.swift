import CoreGraphics
import XCTest
@testable import ScreenCommanderCore

final class AppSettingsTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() {
        // Fixed name: per-test UUID suites left one empty plist each in ~/Library/Preferences.
        suite = "de.coding9.screencommander.tests"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testDefaults() {
        let s = AppSettingsStore(defaults: defaults).load()
        XCTAssertEqual(s, .default)
        XCTAssertTrue(s.reconnectAllOnLaunch)
        XCTAssertTrue(s.reconnectAllOnQuit)
        XCTAssertEqual(s.watcher.interval, 1.0)
        XCTAssertEqual(s.watcher.debounceCount, 3)
        XCTAssertEqual(s.macInput(for: AppSettings.zowieUUID), 0x0F)
        XCTAssertNil(s.macInput(for: "other"))
        XCTAssertEqual(s.inputOptions(for: AppSettings.zowieUUID), [0x0F, 0x03, 0x11, 0x12])
    }

    func testRoundtrip() {
        let store = AppSettingsStore(defaults: defaults)
        var s = AppSettings()
        let display = makeDisplay(5, uuid: "Z", main: true)
        let snap = DisplayArrangement.capture([display, makeDisplay(3, uuid: "D", origin: CGPoint(x: 2560, y: 0))],
                                              now: Date(timeIntervalSince1970: 100))
        s.disconnectedDisplays["Z"] = DisconnectedDisplayRecord(display: display, arrangement: snap,
                                                                at: Date(timeIntervalSince1970: 200))
        s.profiles = [SwitchProfileConfig(name: "Zum PC", displayUUID: "Z", targetInput: 0x11)]
        s.watcher = WatcherConfig(enabled: true, displayUUID: "Z", interval: 0.5, debounceCount: 2)
        s.displayPreferences["D"] = DisplayPreferences(macInput: 0x0F, inputs: [0x0F, 0x11])
        s.reconnectAllOnQuit = false
        store.save(s)

        let loaded = AppSettingsStore(defaults: defaults).load()
        XCTAssertEqual(loaded, s)
        XCTAssertEqual(loaded.disconnectedDisplays["Z"]?.lastDisplayID, 5)
        XCTAssertEqual(loaded.disconnectedDisplays["Z"]?.arrangement.mainUUID, "Z")
        XCTAssertEqual(loaded.disconnectedDisplays["Z"]?.displayInfo.isEnabled, false)
    }

    func testRecordOriginRoundtripAndLegacyDecode() throws {
        let snap = DisplayArrangement.capture([makeDisplay(5, uuid: "Z", main: true)])
        var record = DisconnectedDisplayRecord(display: makeDisplay(5, uuid: "Z", main: true), arrangement: snap,
                                               origin: .watcher)
        let data = try JSONEncoder().encode(record)
        XCTAssertEqual(try JSONDecoder().decode(DisconnectedDisplayRecord.self, from: data).origin, .watcher)
        record.origin = nil
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as! [String: Any]
        json["origin"] = nil
        let legacy = try JSONDecoder().decode(DisconnectedDisplayRecord.self,
                                              from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(legacy.origin)
    }

    func testUpdateIsReadModifyWrite() {
        let store = AppSettingsStore(defaults: defaults)
        store.update { $0.reconnectAllOnLaunch = false }
        let result = store.update { $0.watcher.enabled = true }
        XCTAssertFalse(result.reconnectAllOnLaunch)
        XCTAssertTrue(store.load().watcher.enabled)
    }

    func testPartialJSONFallsBackToDefaults() throws {
        let json = #"{"reconnectAllOnQuit":false,"watcher":{"enabled":true}}"#
        defaults.set(Data(json.utf8), forKey: AppSettingsStore.key)
        let s = AppSettingsStore(defaults: defaults).load()
        XCTAssertFalse(s.reconnectAllOnQuit)
        XCTAssertTrue(s.reconnectAllOnLaunch)
        XCTAssertTrue(s.watcher.enabled)
        XCTAssertEqual(s.watcher.interval, 1.0)
        XCTAssertEqual(s.watcher.debounceCount, 3)
        XCTAssertEqual(s.macInput(for: AppSettings.zowieUUID), 0x0F)
    }

    func testCorruptDataYieldsDefaults() {
        defaults.set(Data("nope".utf8), forKey: AppSettingsStore.key)
        XCTAssertEqual(AppSettingsStore(defaults: defaults).load(), .default)
        XCTAssertEqual(defaults.data(forKey: AppSettingsStore.key + ".corrupt"), Data("nope".utf8))
    }
}
