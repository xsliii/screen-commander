import CoreGraphics
import Foundation
import XCTest
@testable import ScreenCommanderCore

/// DDC fake with scripted 0x60 reads and an event log shared with the profile environment.
final class ScriptedDDC: DDCControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _input: UInt16
    private var _script: [Result<UInt16, DDCError>] = []
    private var _events: [String] = []
    var failWrites = false

    init(input: UInt16) { _input = input }

    var input: UInt16 { lock.withLock { _input } }
    var events: [String] { lock.withLock { _events } }
    var writes: [UInt16] {
        events.compactMap { $0.hasPrefix("write ") ? UInt16($0.dropFirst(6), radix: 16) : nil }
    }

    func script(_ reads: [Result<UInt16, DDCError>]) { lock.withLock { _script = reads } }
    func log(_ event: String) { lock.withLock { _events.append(event) } }

    func read(vcp: UInt8, for displayID: CGDirectDisplayID) throws -> (current: UInt16, max: UInt16) {
        try lock.withLock {
            _events.append("read")
            if !_script.isEmpty { return (try _script.removeFirst().get(), 0x11) }
            return (_input, 0x11)
        }
    }

    func write(vcp: UInt8, value: UInt16, for displayID: CGDirectDisplayID) throws {
        try lock.withLock {
            if failWrites { throw DDCError.writeFailed(-1) }
            _events.append(String(format: "write %02X", value))
            _input = value
        }
    }
}

final class SwitchProfileTests: XCTestCase {
    private let profile = SwitchProfileConfig(name: "Zum PC", displayUUID: "Z", targetInput: 0x11)

    private struct Options {
        var connected = true
        var refuse = false
        var failDisconnect = false
        var failConnect = false
        var found = true
    }

    private func runner(_ ddc: ScriptedDDC, _ opts: Options) -> SwitchProfileRunner {
        let connected = Box(opts.connected)
        let env = SwitchProfileEnvironment(
            ddc: ddc,
            macInput: { $0 == "Z" ? 0x0F : nil },
            locate: { _ in opts.found ? DisplayPresence(displayID: 5, isConnected: connected.value) : nil },
            validateDisconnect: { _ in
                ddc.log("validate")
                if opts.refuse { throw DisplayToggleError.noVisibleDisplayRemaining(5) }
            },
            disconnect: { _ in
                ddc.log("disconnect")
                if opts.failDisconnect { throw DisplayToggleError.lastActiveDisplay(5) }
                connected.value = false
            },
            connect: { _ in
                ddc.log("connect")
                if opts.failConnect { throw DisplayControllerError.connectTimeout("Z") }
                connected.value = true
                return 5
            },
            sleep: { s in ddc.log("sleep \(s)") }
        )
        return SwitchProfileRunner(environment: env)
    }

    // MARK: Zum Gerät

    func testToDeviceValidatesSwitchesWaitsThenDisconnects() async throws {
        let ddc = ScriptedDDC(input: 0x0F)
        let report = try await runner(ddc, Options()).run(profile, direction: .toDevice)
        XCTAssertEqual(ddc.events, ["validate", "write 11", "sleep 0.5", "disconnect"])
        XCTAssertTrue(report.inputWritten)
        XCTAssertTrue(report.disconnected)
    }

    func testToDeviceRefusedBySafetyRuleDoesNotTouchInput() async {
        let ddc = ScriptedDDC(input: 0x0F)
        do {
            _ = try await runner(ddc, Options(refuse: true)).run(profile, direction: .toDevice)
            XCTFail("expected refusal")
        } catch {
            XCTAssertEqual(error as? DisplayToggleError, .noVisibleDisplayRemaining(5))
        }
        XCTAssertEqual(ddc.events, ["validate"])
        XCTAssertEqual(ddc.input, 0x0F)
    }

    func testToDeviceDisconnectFailureRevertsInput() async {
        let ddc = ScriptedDDC(input: 0x0F)
        do {
            _ = try await runner(ddc, Options(failDisconnect: true)).run(profile, direction: .toDevice)
            XCTFail("expected failure")
        } catch {}
        XCTAssertEqual(ddc.writes, [0x11, 0x0F])
        XCTAssertEqual(ddc.input, 0x0F, "display must stay visible on the Mac")
    }

    func testToDeviceInputWriteFailureDoesNotDisconnect() async {
        let ddc = ScriptedDDC(input: 0x0F)
        ddc.failWrites = true
        do {
            _ = try await runner(ddc, Options()).run(profile, direction: .toDevice)
            XCTFail("expected failure")
        } catch {
            guard case SwitchProfileError.inputWriteFailed = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(ddc.events.contains("disconnect"))
    }

    func testToDeviceWithoutDisconnectOnlySwitchesInput() async throws {
        var p = profile
        p.disconnectDisplay = false
        let ddc = ScriptedDDC(input: 0x0F)
        let report = try await runner(ddc, Options()).run(p, direction: .toDevice)
        XCTAssertEqual(ddc.events, ["validate", "write 11"])
        XCTAssertFalse(report.disconnected)
    }

    func testToDeviceWithoutDisconnectRefusedBySafetyRuleKeepsInput() async {
        var p = profile
        p.disconnectDisplay = false
        let ddc = ScriptedDDC(input: 0x0F)
        do {
            _ = try await runner(ddc, Options(refuse: true)).run(p, direction: .toDevice)
            XCTFail("expected refusal")
        } catch {}
        XCTAssertEqual(ddc.events, ["validate"])
        XCTAssertEqual(ddc.input, 0x0F)
    }

    func testToDeviceWhenAlreadyDisconnectedOnlySwitchesInput() async throws {
        let ddc = ScriptedDDC(input: 0x0F)
        _ = try await runner(ddc, Options(connected: false)).run(profile, direction: .toDevice)
        XCTAssertEqual(ddc.events, ["write 11"])
    }

    func testUnknownDisplayThrows() async {
        let ddc = ScriptedDDC(input: 0x0F)
        do {
            _ = try await runner(ddc, Options(found: false)).run(profile, direction: .toDevice)
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? SwitchProfileError, .displayNotFound("Z"))
        }
    }

    // MARK: Zum Mac

    func testToMacSwitchesInputConnectsAndConfirms() async throws {
        let ddc = ScriptedDDC(input: 0x11)
        let report = try await runner(ddc, Options(connected: false)).run(profile, direction: .toMac)
        XCTAssertEqual(ddc.events, ["write 0F", "connect", "read"])
        XCTAssertTrue(report.connected)
        XCTAssertTrue(report.inputConfirmed)
        XCTAssertEqual(report.inputRewrites, 0)
        XCTAssertTrue(report.warnings.isEmpty)
    }

    func testToMacRewritesWhileMonitorHuntsAway() async throws {
        let ddc = ScriptedDDC(input: 0x11)
        let r = runner(ddc, Options(connected: false))
        // After connect the monitor jumps to HDMI1 again twice before it sticks to DP.
        ddc.script([.success(0x11), .success(0x11)])
        let report = try await r.run(profile, direction: .toMac)
        XCTAssertTrue(report.inputConfirmed)
        XCTAssertEqual(report.inputRewrites, 2)
        XCTAssertEqual(ddc.writes, [0x0F, 0x0F, 0x0F])
    }

    func testToMacGivesUpAfterThreeRewrites() async throws {
        let ddc = ScriptedDDC(input: 0x11)
        ddc.script(Array(repeating: .success(0x11), count: 10))
        let report = try await runner(ddc, Options(connected: false)).run(profile, direction: .toMac)
        XCTAssertFalse(report.inputConfirmed)
        XCTAssertEqual(report.inputRewrites, 3)
        XCTAssertEqual(ddc.writes.count, 4)  // initial + 3 rewrites
        XCTAssertEqual(report.warnings, ["Mac-Eingang nicht bestätigt"])
    }

    func testToMacTransientReadErrorsDoNotRewrite() async throws {
        let ddc = ScriptedDDC(input: 0x11)
        ddc.script([.failure(.invalidReply(.badChecksum(expected: 0x5A, actual: 0))), .failure(.timeout)])
        let report = try await runner(ddc, Options(connected: false)).run(profile, direction: .toMac)
        XCTAssertTrue(report.inputConfirmed)
        XCTAssertEqual(report.inputRewrites, 0)
        XCTAssertEqual(ddc.writes, [0x0F])
    }

    func testToMacWhenConnectedSkipsConnect() async throws {
        let ddc = ScriptedDDC(input: 0x11)
        let report = try await runner(ddc, Options(connected: true)).run(profile, direction: .toMac)
        XCTAssertFalse(ddc.events.contains("connect"))
        XCTAssertFalse(report.connected)
        XCTAssertTrue(report.inputConfirmed)
    }

    func testToMacConnectFailureThrows() async {
        let ddc = ScriptedDDC(input: 0x11)
        do {
            _ = try await runner(ddc, Options(connected: false, failConnect: true)).run(profile, direction: .toMac)
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? DisplayControllerError, .connectTimeout("Z"))
        }
    }

    func testToMacInputWriteFailureIsWarningAndStillConnects() async throws {
        let ddc = ScriptedDDC(input: 0x0F)
        ddc.failWrites = true
        let report = try await runner(ddc, Options(connected: false)).run(profile, direction: .toMac)
        XCTAssertTrue(report.connected)
        XCTAssertFalse(report.inputWritten)
        XCTAssertTrue(report.inputConfirmed)
        XCTAssertEqual(report.warnings.count, 1)
    }

    func testToMacWithoutMacInputThrows() async {
        let p = SwitchProfileConfig(name: "X", displayUUID: "OTHER", targetInput: 0x11)
        do {
            _ = try await runner(ScriptedDDC(input: 0x0F), Options()).run(p, direction: .toMac)
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? SwitchProfileError, .noMacInput("OTHER"))
        }
    }

    // MARK: Defaults

    func testDefaultProfileCreatedOnlyWhenEmpty() {
        var s = AppSettings()
        XCTAssertTrue(s.ensureDefaultProfiles())
        XCTAssertEqual(s.profiles, [.zowieDefault])
        XCTAssertEqual(s.profiles[0].name, "Zum PC")
        XCTAssertEqual(s.profiles[0].targetInput, 0x11)
        XCTAssertEqual(s.profiles[0].displayUUID, AppSettings.zowieUUID)
        XCTAssertTrue(s.profiles[0].disconnectDisplay)
        XCTAssertFalse(s.ensureDefaultProfiles())

        var custom = AppSettings(profiles: [SwitchProfileConfig(name: "A", displayUUID: "X", targetInput: 0x12)])
        XCTAssertFalse(custom.ensureDefaultProfiles())
        XCTAssertEqual(custom.profiles.count, 1)
    }

    func testWatchedDisplayDefaultsToZowie() {
        var s = AppSettings()
        XCTAssertEqual(s.watchedDisplayUUID, AppSettings.zowieUUID)
        XCTAssertEqual(s.macInput(for: s.watchedDisplayUUID), 0x0F)
        s.watcher.displayUUID = "D"
        XCTAssertEqual(s.watchedDisplayUUID, "D")
    }
}
