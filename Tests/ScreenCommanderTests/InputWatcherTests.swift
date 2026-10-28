import CoreGraphics
import Foundation
import XCTest
@testable import ScreenCommanderCore

final class InputWatcherStateMachineTests: XCTestCase {
    private let dp: UInt16 = 0x0F
    private let hdmi1: UInt16 = 0x11
    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)

    private func machine(debounce: Int = 3, autoDisconnect: Bool = true, autoReconnect: Bool = true)
        -> InputWatcherStateMachine {
        InputWatcherStateMachine(policy: InputWatcherPolicy(macInput: 0x0F, debounceCount: debounce,
                                                           autoDisconnect: autoDisconnect,
                                                           autoReconnect: autoReconnect))
    }

    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    /// Feeds readings one second apart starting at `start`; returns the actions (nil = none) per reading.
    private func feed(_ m: inout InputWatcherStateMachine, _ readings: [WatcherReading], connected: Bool,
                      start: TimeInterval = 0) -> [WatcherAction?] {
        readings.enumerated().map { i, r in m.observe(r, isConnected: connected, at: at(start + Double(i))) }
    }

    // MARK: Disconnect side

    func testDisconnectsAfterDebounceForeignReadings() {
        var m = machine()
        XCTAssertNil(m.observe(.input(dp), isConnected: true, at: at(0)))
        XCTAssertEqual(m.phase, .onMac)
        let actions = feed(&m, [.input(hdmi1), .input(hdmi1), .input(hdmi1)], connected: true, start: 1)
        XCTAssertEqual(actions, [nil, nil, .disconnect])
        XCTAssertEqual(m.pendingAction, .disconnect)
    }

    func testMacReadingResetsForeignCount() {
        var m = machine()
        let actions = feed(&m, [.input(hdmi1), .input(hdmi1), .input(dp), .input(hdmi1), .input(hdmi1)],
                           connected: true)
        XCTAssertEqual(actions, [nil, nil, nil, nil, nil])
        XCTAssertEqual(m.awayCount, 2)
        XCTAssertEqual(m.phase, .onMac)
    }

    func testTransientErrorsNeitherCountNorReset() {
        var m = machine()
        _ = m.observe(.input(dp), isConnected: true, at: at(0))
        let bad = WatcherReading.failure("invalid reply: bad checksum (got 0x00)")
        let actions = feed(&m, [.input(hdmi1), bad, .input(hdmi1), bad, bad, .input(hdmi1)], connected: true, start: 1)
        XCTAssertEqual(actions, [nil, nil, nil, nil, nil, .disconnect])
    }

    func testErrorsAloneNeverTriggerAnything() {
        var m = machine()
        _ = m.observe(.input(dp), isConnected: true, at: at(0))
        let actions = feed(&m, Array(repeating: .failure("timeout"), count: 20), connected: true, start: 1)
        XCTAssertTrue(actions.allSatisfy { $0 == nil })
        XCTAssertEqual(m.phase, .onMac)
        XCTAssertEqual(m.awayCount, 0)
    }

    // MARK: Power button (VCP 0xD6)

    func testPowerOffDisconnectsAfterDebounce() {
        var m = machine()
        _ = m.observe(.input(dp), isConnected: true, at: at(0))
        let bad = WatcherReading.failure("empty reply (all zero)")
        let actions = feed(&m, [.poweredOff(5), bad, .poweredOff(5), .poweredOff(5)], connected: true, start: 1)
        XCTAssertEqual(actions, [nil, nil, nil, .disconnect])
        XCTAssertEqual(m.phase, .poweredOff)
        m.actionFinished(.disconnect, success: true, at: at(5))
        XCTAssertEqual(m.phase, .poweredOff)
        XCTAssertTrue(m.disconnectedForPowerOff)
    }

    func testMacInputReadingResetsPowerOffCount() {
        var m = machine()
        let actions = feed(&m, [.poweredOff(5), .poweredOff(5), .input(dp), .poweredOff(5), .poweredOff(5)],
                           connected: true)
        XCTAssertTrue(actions.allSatisfy { $0 == nil })
        XCTAssertEqual(m.offCount, 2)
    }

    func testPowerOnReconnectsImmediatelyWithoutGrace() {
        var m = machine()
        _ = feed(&m, [.poweredOff(5), .poweredOff(5), .poweredOff(5)], connected: true)
        m.actionFinished(.disconnect, success: true, at: at(3))
        // Still off while disconnected: nothing happens.
        XCTAssertEqual(feed(&m, [.poweredOff(5), .poweredOff(5)], connected: false, start: 4), [nil, nil])
        XCTAssertEqual(m.phase, .poweredOff)
        // Turned on 2 s after the disconnect (inside ownDisconnectGrace): one Mac reading suffices.
        XCTAssertEqual(m.observe(.input(dp), isConnected: false, at: at(5)), .reconnect)
        m.actionFinished(.reconnect, success: true, at: at(6))
        XCTAssertEqual(m.phase, .onMac)
        XCTAssertFalse(m.disconnectedForPowerOff)
    }

    func testPowerOnOnForeignInputStaysDisconnected() {
        var m = machine()
        _ = feed(&m, [.poweredOff(5), .poweredOff(5), .poweredOff(5)], connected: true)
        m.actionFinished(.disconnect, success: true, at: at(3))
        XCTAssertEqual(feed(&m, [.input(hdmi1), .input(hdmi1), .input(hdmi1)], connected: false, start: 20),
                       [nil, nil, nil])
        XCTAssertEqual(m.phase, .disconnectedByApp)
    }

    func testRefusedPowerOffDisconnectBacksOff() {
        var m = machine()
        _ = feed(&m, [.poweredOff(5), .poweredOff(5), .poweredOff(5)], connected: true)
        m.actionFinished(.disconnect, success: false, at: at(3))
        XCTAssertEqual(m.phase, .suspended(until: at(13)))
        XCTAssertEqual(feed(&m, [.poweredOff(5), .poweredOff(5), .poweredOff(5)], connected: true, start: 4),
                       [nil, nil, nil])
    }

    func testClassifyStandbyOnMacInputWhileDisconnectedCountsAsMac() {
        let policy = InputWatcherPolicy(macInput: 0x0F)
        // Disconnected, user switched to DP: no signal -> DPM standby, but waiting for the Mac.
        XCTAssertEqual(InputWatcher.classify(power: 4, input: .success(dp), isConnected: false, lastInput: dp, policy: policy),
                       .input(dp))
        // Power button: input still reads DP, but the monitor is off.
        XCTAssertEqual(InputWatcher.classify(power: 5, input: .success(dp), isConnected: false, lastInput: dp, policy: policy),
                       .poweredOff(5))
        // Standby on a foreign input stays "off".
        XCTAssertEqual(InputWatcher.classify(power: 4, input: .success(hdmi1), isConnected: false, lastInput: dp, policy: policy),
                       .poweredOff(4))
        // Connected: any non-on power mode means off.
        XCTAssertEqual(InputWatcher.classify(power: 4, input: .success(dp), isConnected: true, lastInput: dp, policy: policy),
                       .poweredOff(4))
        // XL2750 on DP without signal reports 5 too: a switch from HDMI1 to DP still counts as Mac.
        XCTAssertEqual(InputWatcher.classify(power: 5, input: .success(dp), isConnected: false, lastInput: hdmi1,
                                             policy: policy), .input(dp))
        // Unknown power falls back to the input.
        XCTAssertEqual(InputWatcher.classify(power: nil, input: .success(hdmi1), isConnected: true, lastInput: dp, policy: policy),
                       .input(hdmi1))
    }

    func testSwitchBackToMacAfterPowerCycleReconnectsOnFirstReading() {
        var m = machine()
        _ = feed(&m, [.poweredOff(5), .poweredOff(5), .poweredOff(5)], connected: true)
        m.actionFinished(.disconnect, success: true, at: at(3))
        // Power on lands on HDMI1 (PC), then the user switches to DP.
        XCTAssertEqual(feed(&m, [.input(hdmi1), .input(hdmi1)], connected: false, start: 20), [nil, nil])
        XCTAssertEqual(m.observe(.input(dp), isConnected: false, at: at(22)), .reconnect)
    }

    func testSwitchBackToMacSkipsGraceAndDebounce() {
        var m = machine()
        _ = feed(&m, [.input(hdmi1), .input(hdmi1), .input(hdmi1)], connected: true)
        m.actionFinished(.disconnect, success: true, at: at(3))
        XCTAssertNil(m.observe(.input(hdmi1), isConnected: false, at: at(4)))
        XCTAssertEqual(m.observe(.input(dp), isConnected: false, at: at(5)), .reconnect)
    }

    func testForeignInputAtStartDisconnects() {
        var m = machine()
        XCTAssertEqual(feed(&m, [.input(hdmi1), .input(hdmi1), .input(hdmi1)], connected: true), [nil, nil, .disconnect])
    }

    func testHighByteIsIgnoredWhenComparing() {
        var m = machine()
        let actions = feed(&m, [.input(0x0F0F), .input(0x0F0F), .input(0x0F0F), .input(0x0F0F)], connected: true)
        XCTAssertTrue(actions.allSatisfy { $0 == nil })
        XCTAssertEqual(m.phase, .onMac)
    }

    func testDebounceOfOneActsImmediately() {
        var m = machine(debounce: 1)
        XCTAssertEqual(m.observe(.input(hdmi1), isConnected: true, at: at(0)), .disconnect)
    }

    func testNoActionWhileActionPending() {
        var m = machine(debounce: 1)
        XCTAssertEqual(m.observe(.input(hdmi1), isConnected: true, at: at(0)), .disconnect)
        XCTAssertNil(m.observe(.input(hdmi1), isConnected: true, at: at(1)))
        XCTAssertNil(m.observe(.input(dp), isConnected: false, at: at(2)))
    }

    func testAutoDisconnectOffOnlyMarksAway() {
        var m = machine(autoDisconnect: false)
        let actions = feed(&m, [.input(hdmi1), .input(hdmi1), .input(hdmi1), .input(0x12)], connected: true)
        XCTAssertTrue(actions.allSatisfy { $0 == nil })
        XCTAssertEqual(m.phase, .away(0x12))
        _ = m.observe(.input(dp), isConnected: true, at: at(10))
        XCTAssertEqual(m.phase, .onMac)
    }

    func testFailedDisconnectStaysAwayWithoutRetryUntilBackOnMac() {
        var m = machine()
        XCTAssertEqual(feed(&m, [.input(hdmi1), .input(hdmi1), .input(hdmi1)], connected: true).last, .disconnect)
        m.actionFinished(.disconnect, success: false, at: at(3))
        XCTAssertEqual(m.phase, .away(hdmi1))
        let later = feed(&m, Array(repeating: .input(hdmi1), count: 10), connected: true, start: 4)
        XCTAssertTrue(later.allSatisfy { $0 == nil }, "no retry spam after a refused disconnect")
        // Back on the Mac, then away again -> new attempt.
        _ = m.observe(.input(dp), isConnected: true, at: at(20))
        XCTAssertEqual(m.phase, .onMac)
        XCTAssertEqual(feed(&m, [.input(hdmi1), .input(hdmi1), .input(hdmi1)], connected: true, start: 21).last,
                       .disconnect)
    }

    // MARK: Reconnect side

    func testGraceAfterOwnDisconnectBlocksReconnect() {
        var m = machine()
        // Disconnected while the last valid reading was DP (no foreign -> Mac switch afterwards).
        _ = m.observe(.input(dp), isConnected: true, at: at(0))
        m.actionFinished(.disconnect, success: true, at: at(3))
        XCTAssertEqual(m.phase, .disconnectedByApp)
        let inGrace = feed(&m, Array(repeating: .input(dp), count: 7),
                           connected: false, start: 4)  // t = 4 ... 10 (< 3 + 8)
        XCTAssertTrue(inGrace.allSatisfy { $0 == nil })
        XCTAssertEqual(m.macCount, 0)
        let after = feed(&m, [.input(dp), .input(dp), .input(dp)], connected: false, start: 11)
        XCTAssertEqual(after, [nil, nil, .reconnect])
    }

    func testAutoReconnectAfterDebounceWhenDisconnected() {
        var m = machine()  // e.g. after relaunch: no own-disconnect timestamp, no grace, no known last input
        XCTAssertEqual(feed(&m, [.input(dp), .input(dp), .input(dp)], connected: false), [nil, nil, .reconnect])
        m.actionFinished(.reconnect, success: true, at: at(4))
        XCTAssertEqual(m.phase, .onMac)
    }

    func testForeignReadingResetsReconnectCount() {
        var m = machine()
        let actions = feed(&m, [.input(dp), .input(dp), .input(hdmi1)], connected: false)
        XCTAssertTrue(actions.allSatisfy { $0 == nil })
        XCTAssertEqual(m.macCount, 0)
    }

    func testErrorsDoNotBreakReconnectDebounce() {
        var m = machine()
        let bad = WatcherReading.failure("bad checksum")
        XCTAssertEqual(feed(&m, [.input(dp), bad, .input(dp), bad, .input(dp)], connected: false).last, .reconnect)
    }

    func testAutoReconnectOff() {
        var m = machine(autoReconnect: false)
        let actions = feed(&m, Array(repeating: .input(dp), count: 10), connected: false)
        XCTAssertTrue(actions.allSatisfy { $0 == nil })
        XCTAssertEqual(m.phase, .disconnectedByApp)
    }

    func testFailedReconnectBacksOff() {
        var m = machine()
        _ = feed(&m, [.input(dp), .input(dp), .input(dp)], connected: false)
        m.actionFinished(.reconnect, success: false, at: at(3))
        XCTAssertEqual(m.phase, .suspended(until: at(13)))
        XCTAssertTrue(feed(&m, Array(repeating: .input(dp), count: 9), connected: false, start: 4).allSatisfy { $0 == nil })
        XCTAssertEqual(feed(&m, [.input(dp), .input(dp), .input(dp)], connected: false, start: 13), [nil, nil, .reconnect])
    }

    func testConnectedFromElsewhereLeavesDisconnectedPhase() {
        var m = machine()
        _ = m.observe(.input(hdmi1), isConnected: false, at: at(0))
        XCTAssertEqual(m.phase, .disconnectedByApp)
        _ = m.observe(.input(dp), isConnected: true, at: at(1))
        XCTAssertEqual(m.phase, .onMac)
    }

    // MARK: Suspension

    func testManualActionSuspendsForGrace() {
        var m = machine()
        _ = m.observe(.input(dp), isConnected: true, at: at(0))
        _ = m.observe(.input(hdmi1), isConnected: true, at: at(1))
        m.suspendAfterManualAction(at: at(2))
        XCTAssertEqual(m.phase, .suspended(until: at(12)))
        XCTAssertEqual(m.awayCount, 0)
        let suspended = feed(&m, Array(repeating: .input(hdmi1), count: 10), connected: true, start: 2)  // 2 ... 11
        XCTAssertTrue(suspended.allSatisfy { $0 == nil })
        XCTAssertEqual(m.phase, .suspended(until: at(12)))
        // After the grace a fresh debounce is required.
        XCTAssertEqual(feed(&m, [.input(hdmi1), .input(hdmi1), .input(hdmi1)], connected: true, start: 12),
                       [nil, nil, .disconnect])
    }

    func testSuspensionAlsoBlocksReconnect() {
        var m = machine()
        m.suspendAfterManualAction(at: at(0))
        XCTAssertTrue(feed(&m, Array(repeating: .input(dp), count: 10), connected: false).allSatisfy { $0 == nil })
        XCTAssertEqual(feed(&m, [.input(dp), .input(dp), .input(dp)], connected: false, start: 10).last, .reconnect)
    }

    func testRepeatedSuspensionExtendsButNeverShortens() {
        var m = machine()
        m.suspendAfterManualAction(at: at(5))
        m.suspend(until: at(8))
        XCTAssertEqual(m.phase, .suspended(until: at(15)))
        m.suspendAfterManualAction(at: at(10))
        XCTAssertEqual(m.phase, .suspended(until: at(20)))
    }

    func testPolicyFromConfig() {
        let p = InputWatcherPolicy(config: WatcherConfig(enabled: true, debounceCount: 0, autoDisconnect: false), macInput: 0x0F)
        XCTAssertEqual(p.debounceCount, 1)
        XCTAssertFalse(p.autoDisconnect)
        XCTAssertTrue(p.autoReconnect)
        XCTAssertTrue(p.isMacInput(0x0F0F))
        XCTAssertFalse(p.isMacInput(0x11))
    }
}

// MARK: - Runner

/// Thread-safe mutable box for test closures.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
    func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&_value) } }
}

final class InputWatcherRunnerTests: XCTestCase {
    private struct World {
        var presence: DisplayPresence? = DisplayPresence(displayID: 5, isConnected: true)
        var reads: [Result<UInt16, DDCError>] = []
        var fallbackInput: UInt16 = 0x0F
        var performed: [WatcherAction] = []
        var performResult = true
        var statuses: [InputWatcherStatus] = []
        var now = Date(timeIntervalSinceReferenceDate: 0)
    }

    private func makeWatcher(_ world: Box<World>, debounce: Int = 2,
                             sleep: @escaping @Sendable (TimeInterval) async -> Void = { _ in }) -> InputWatcher {
        let env = InputWatcherEnvironment(
            locate: { _ in world.value.presence },
            readInput: { _ in
                var next: Result<UInt16, DDCError>?
                world.mutate { w in next = w.reads.isEmpty ? nil : w.reads.removeFirst() }
                return try next?.get() ?? world.value.fallbackInput
            },
            perform: { action, _ in
                world.mutate { w in
                    w.performed.append(action)
                    if w.performResult { w.presence?.isConnected = (action == .reconnect) }
                }
                return world.value.performResult
            },
            onUpdate: { s in world.mutate { $0.statuses.append(s) } },
            now: { world.value.now },
            sleep: sleep
        )
        return InputWatcher(uuid: "Z", policy: InputWatcherPolicy(macInput: 0x0F, debounceCount: debounce),
                            environment: env)
    }

    private func tick(_ w: InputWatcher, _ world: Box<World>, times: Int = 1) async {
        for _ in 0..<times {
            await w.tick()
            world.mutate { $0.now += 1 }
        }
    }

    func testFullCycleDisconnectGraceReconnect() async {
        let world = Box(World())
        let w = makeWatcher(world)
        world.mutate { $0.fallbackInput = 0x11 }
        world.mutate { $0.reads = [.failure(.invalidReply(.badChecksum(expected: 0x5A, actual: 0)))] }
        await tick(w, world, times: 3)  // error, 0x11, 0x11
        XCTAssertEqual(world.value.performed, [.disconnect])
        let phaseAfterDisconnect = await w.phase
        XCTAssertEqual(phaseAfterDisconnect, .disconnectedByApp)

        world.mutate { $0.fallbackInput = 0x0F }  // user switches back to DP: reconnect on the first reading
        await tick(w, world)
        XCTAssertEqual(world.value.performed, [.disconnect, .reconnect])
        let phase = await w.phase
        XCTAssertEqual(phase, .onMac)
        XCTAssertEqual(world.value.statuses.last?.lastInput, 0x0F)
    }

    func testSkipsTickWhenDisplayUnavailable() async {
        let world = Box(World())
        world.mutate {
            $0.presence = nil
            $0.fallbackInput = 0x11
        }
        let w = makeWatcher(world, debounce: 1)
        await tick(w, world, times: 5)
        XCTAssertTrue(world.value.performed.isEmpty)
        XCTAssertTrue(world.value.statuses.isEmpty)
    }

    func testReadErrorIsReportedInStatus() async {
        let world = Box(World())
        world.mutate { $0.reads = [.failure(.timeout)] }
        let w = makeWatcher(world)
        await tick(w, world)
        XCTAssertEqual(world.value.statuses.last?.lastReadError, "DDC operation timed out")
        XCTAssertNil(world.value.statuses.last?.lastInput)
    }

    func testManualSuspendStopsActions() async {
        let world = Box(World())
        world.mutate { $0.fallbackInput = 0x11 }
        let w = makeWatcher(world)
        await w.suspendAfterManualAction()
        await tick(w, world, times: 10)
        XCTAssertTrue(world.value.performed.isEmpty)
        await tick(w, world, times: 2)
        XCTAssertEqual(world.value.performed, [.disconnect])
    }

    func testRefusedDisconnectIsNotRetried() async {
        let world = Box(World())
        world.mutate {
            $0.fallbackInput = 0x11
            $0.performResult = false
        }
        let w = makeWatcher(world)
        await tick(w, world, times: 10)
        XCTAssertEqual(world.value.performed, [.disconnect])
        let phase = await w.phase
        XCTAssertEqual(phase, .away(0x11))
    }

    func testStartStop() async {
        let world = Box(World())
        let w = makeWatcher(world) { _ in try? await Task.sleep(nanoseconds: 5_000_000) }
        await w.start()
        var running = await w.isRunning
        XCTAssertTrue(running)
        await w.stop()
        running = await w.isRunning
        XCTAssertFalse(running)
        XCTAssertEqual(world.value.statuses.last?.isRunning, false)
    }

    func testStoppedWatcherNeverActs() async {
        let world = Box(World())
        let w = makeWatcher(world, debounce: 1)
        world.mutate { $0.fallbackInput = 0x11 }
        await w.stop()
        await tick(w, world, times: 3)
        XCTAssertEqual(world.value.performed, [])
    }
}
