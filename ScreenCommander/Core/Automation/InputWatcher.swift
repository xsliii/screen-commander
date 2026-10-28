import CoreGraphics
import Foundation
import os

// MARK: - Model

/// Where the watched display currently is, as far as the watcher knows.
public enum WatcherPhase: Equatable, Sendable {
    /// No valid reading yet (start, after suspension).
    case idle
    /// Connected and showing the Mac input.
    case onMac
    /// Connected but showing another input; no (further) automatic disconnect until it returns to the Mac.
    case away(UInt16)
    /// Disconnected in macOS by this app; polling continues (DDC works while disconnected).
    case disconnectedByApp
    /// Monitor reports standby/off via VCP 0xD6 (e.g. power button); disconnected or about to be.
    case poweredOff
    /// Paused after a manual action or a failed reconnect.
    case suspended(until: Date)
}

public enum WatcherReading: Equatable, Sendable {
    case input(UInt16)
    /// VCP 0xD6 reports a power mode other than "on" (1); value is the raw mode (XL2750 power button: 5).
    case poweredOff(UInt16)
    /// Any read error (bad checksum while switching, timeout, ...). Never counts as an input change.
    case failure(String)
}

public enum WatcherAction: Equatable, Sendable {
    case disconnect
    case reconnect
}

public struct InputWatcherPolicy: Equatable, Sendable {
    /// VCP 0x60 value of the Mac input (compared on the low byte).
    public var macInput: UInt16
    /// Consecutive valid readings required before acting.
    public var debounceCount: Int
    /// Valid Mac readings required to reconnect after a power-off disconnect. Low on purpose: after power-on
    /// without a DP signal the monitor starts hunting for another input after ~5 s, and 0x60 reads are flaky then.
    public var powerOnDebounceCount: Int
    public var autoDisconnect: Bool
    public var autoReconnect: Bool
    /// After an own disconnect the monitor hunts for a signal and may briefly report DP; no reconnect meanwhile.
    public var ownDisconnectGrace: TimeInterval
    /// Pause after menu / hotkey / profile actions to avoid ping-pong.
    public var manualActionGrace: TimeInterval
    /// Pause after a failed reconnect.
    public var failureBackoff: TimeInterval

    public init(macInput: UInt16, debounceCount: Int = 3, powerOnDebounceCount: Int = 1,
                autoDisconnect: Bool = true, autoReconnect: Bool = true,
                ownDisconnectGrace: TimeInterval = 8, manualActionGrace: TimeInterval = 10,
                failureBackoff: TimeInterval = 10) {
        self.macInput = macInput
        self.debounceCount = max(1, debounceCount)
        self.powerOnDebounceCount = max(1, powerOnDebounceCount)
        self.autoDisconnect = autoDisconnect
        self.autoReconnect = autoReconnect
        self.ownDisconnectGrace = ownDisconnectGrace
        self.manualActionGrace = manualActionGrace
        self.failureBackoff = failureBackoff
    }

    public init(config: WatcherConfig, macInput: UInt16) {
        self.init(macInput: macInput, debounceCount: config.debounceCount, autoDisconnect: config.autoDisconnect,
                  autoReconnect: config.autoReconnect)
    }

    public func isMacInput(_ value: UInt16) -> Bool { value & 0xFF == macInput & 0xFF }
}

// MARK: - State machine

/// Pure, clock-free state machine; the caller passes time and connection state with every reading.
public struct InputWatcherStateMachine: Sendable {
    public var policy: InputWatcherPolicy
    public private(set) var phase: WatcherPhase = .idle
    public private(set) var lastInput: UInt16?
    /// Consecutive valid non-Mac readings while connected.
    public private(set) var awayCount = 0
    /// Consecutive valid Mac readings while disconnected.
    public private(set) var macCount = 0
    /// Consecutive power-off readings while connected.
    public private(set) var offCount = 0
    /// The last own disconnect was caused by a power-off (enables the fast reconnect path).
    public private(set) var disconnectedForPowerOff = false
    private var pendingPowerOff = false
    public private(set) var pendingAction: WatcherAction?
    private var suspendedUntil: Date?
    private var ownDisconnectAt: Date?

    public init(policy: InputWatcherPolicy) { self.policy = policy }

    /// Feeds one poll result. Returns an action the caller must perform and report via `actionFinished`.
    public mutating func observe(_ reading: WatcherReading, isConnected: Bool, at now: Date) -> WatcherAction? {
        guard pendingAction == nil else { return nil }
        if let until = suspendedUntil {
            if now < until {
                phase = .suspended(until: until)
                return nil
            }
            suspendedUntil = nil
            resetCounters()
            phase = .idle
        }
        switch reading {
        // Errors (e.g. "bad checksum" during an input switch) neither count nor reset.
        case .failure: return nil
        case .poweredOff: return isConnected ? observeConnectedPoweredOff() : observeDisconnectedPoweredOff()
        case .input(let value):
            offCount = 0
            let onMac = policy.isMacInput(value)
            // Foreign -> Mac is a deliberate switch at the monitor; a power cycle keeps the last input.
            let switchedToMac = onMac && lastInput.map { !policy.isMacInput($0) } == true
            lastInput = value
            return isConnected
                ? observeConnected(value, onMac: onMac)
                : observeDisconnected(onMac: onMac, switchedToMac: switchedToMac, at: now)
        }
    }

    private mutating func observeConnectedPoweredOff() -> WatcherAction? {
        macCount = 0
        awayCount = 0
        ownDisconnectAt = nil
        disconnectedForPowerOff = false
        if phase == .disconnectedByApp { phase = .idle }  // connected from elsewhere
        offCount += 1
        guard offCount >= policy.debounceCount else { return nil }
        offCount = 0
        phase = .poweredOff
        guard policy.autoDisconnect else { return nil }
        pendingAction = .disconnect
        pendingPowerOff = true
        return .disconnect
    }

    private mutating func observeDisconnectedPoweredOff() -> WatcherAction? {
        macCount = 0
        awayCount = 0
        offCount = 0
        phase = .poweredOff
        return nil
    }

    private mutating func observeConnected(_ value: UInt16, onMac: Bool) -> WatcherAction? {
        macCount = 0
        ownDisconnectAt = nil
        disconnectedForPowerOff = false
        if phase == .disconnectedByApp { phase = .idle }  // connected from elsewhere
        if onMac {
            awayCount = 0
            phase = .onMac
            return nil
        }
        if case .away = phase {
            phase = .away(value)
            return nil
        }
        awayCount += 1
        guard awayCount >= policy.debounceCount else { return nil }
        awayCount = 0
        guard policy.autoDisconnect else {
            phase = .away(value)
            return nil
        }
        pendingAction = .disconnect
        return .disconnect
    }

    private mutating func observeDisconnected(onMac: Bool, switchedToMac: Bool, at now: Date) -> WatcherAction? {
        awayCount = 0
        phase = .disconnectedByApp
        // Without a signal the monitor hunts back to another input after ~5 s: act on the first reading.
        if switchedToMac, policy.autoReconnect {
            macCount = 0
            pendingAction = .reconnect
            return .reconnect
        }
        // The grace covers the input hunt right after an own disconnect. After a power-off the monitor stays
        // off (0xD6 != 1) until the user turns it on, so a valid "on" reading is real and needs no grace.
        if !disconnectedForPowerOff, let t = ownDisconnectAt, now.timeIntervalSince(t) < policy.ownDisconnectGrace {
            macCount = 0
            return nil
        }
        guard onMac else {
            macCount = 0
            return nil
        }
        macCount += 1
        let needed = disconnectedForPowerOff ? policy.powerOnDebounceCount : policy.debounceCount
        guard macCount >= needed, policy.autoReconnect else { return nil }
        macCount = 0
        pendingAction = .reconnect
        return .reconnect
    }

    public mutating func actionFinished(_ action: WatcherAction, success: Bool, at now: Date) {
        let powerOff = pendingPowerOff
        pendingAction = nil
        pendingPowerOff = false
        resetCounters()
        switch (action, success) {
        case (.disconnect, true):
            phase = powerOff ? .poweredOff : .disconnectedByApp
            ownDisconnectAt = now
            disconnectedForPowerOff = powerOff
        case (.disconnect, false) where powerOff:
            // Safety rule refused (e.g. no other display shows the Mac): retry only after the next power cycle.
            phase = .poweredOff
            suspend(until: now.addingTimeInterval(policy.failureBackoff))
        case (.disconnect, false):
            // Safety rule refused or toggle failed: no retry until the display is back on the Mac.
            phase = .away(lastInput ?? 0)
        case (.reconnect, true):
            phase = .onMac
            ownDisconnectAt = nil
            disconnectedForPowerOff = false
        case (.reconnect, false):
            phase = .disconnectedByApp
            suspend(until: now.addingTimeInterval(policy.failureBackoff))
        }
    }

    /// Ignores readings until `until`; afterwards starts from `.idle` with fresh counters.
    public mutating func suspend(until: Date) {
        suspendedUntil = max(suspendedUntil ?? until, until)
        resetCounters()
        if pendingAction == nil, let suspendedUntil { phase = .suspended(until: suspendedUntil) }
    }

    public mutating func suspendAfterManualAction(at now: Date) {
        suspend(until: now.addingTimeInterval(policy.manualActionGrace))
    }

    public mutating func reset() {
        self = InputWatcherStateMachine(policy: policy)
    }

    private mutating func resetCounters() {
        awayCount = 0
        macCount = 0
        offCount = 0
    }
}

// MARK: - Runner

/// Where a display is right now: the ID usable for DDC (live or last known) and whether macOS shows it.
public struct DisplayPresence: Equatable, Sendable {
    public var displayID: CGDirectDisplayID
    public var isConnected: Bool

    public init(displayID: CGDirectDisplayID, isConnected: Bool) {
        self.displayID = displayID
        self.isConnected = isConnected
    }
}

public struct InputWatcherStatus: Equatable, Sendable {
    public var uuid: String
    public var phase: WatcherPhase
    public var lastInput: UInt16?
    public var lastReadAt: Date?
    public var lastReadError: String?
    public var isRunning: Bool
}

public struct InputWatcherEnvironment: Sendable {
    /// nil = skip this tick (display unknown, unplugged or busy).
    public var locate: @Sendable (_ uuid: String) async -> DisplayPresence?
    public var readInput: @Sendable (_ displayID: CGDirectDisplayID) async throws -> UInt16
    /// VCP 0xD6 power mode; nil = not polled. A failed power read falls back to the input read.
    public var readPower: (@Sendable (_ displayID: CGDirectDisplayID) async throws -> UInt16)?
    /// Performs the action (incl. safety checks); true on success.
    public var perform: @Sendable (_ action: WatcherAction, _ uuid: String) async -> Bool
    public var onUpdate: @Sendable (InputWatcherStatus) async -> Void
    public var now: @Sendable () -> Date
    public var sleep: @Sendable (TimeInterval) async -> Void

    public init(locate: @escaping @Sendable (String) async -> DisplayPresence?,
                readInput: @escaping @Sendable (CGDirectDisplayID) async throws -> UInt16,
                readPower: (@Sendable (CGDirectDisplayID) async throws -> UInt16)? = nil,
                perform: @escaping @Sendable (WatcherAction, String) async -> Bool,
                onUpdate: @escaping @Sendable (InputWatcherStatus) async -> Void = { _ in },
                now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (TimeInterval) async -> Void = { s in
                    try? await Task.sleep(nanoseconds: UInt64(max(0, s) * 1_000_000_000))
                }) {
        self.locate = locate
        self.readInput = readInput
        self.readPower = readPower
        self.perform = perform
        self.onUpdate = onUpdate
        self.now = now
        self.sleep = sleep
    }

    /// VCP 0x60 read through a DDC service, off the caller's executor.
    public static func ddcInputReader(_ ddc: DDCControlling) -> @Sendable (CGDirectDisplayID) async throws -> UInt16 {
        { id in
            try await Task.detached { try ddc.read(vcp: VCPCode.inputSource.rawValue, for: id).current }.value
        }
    }

    /// VCP 0xD6 read through a DDC service, off the caller's executor.
    public static func ddcPowerReader(_ ddc: DDCControlling) -> @Sendable (CGDirectDisplayID) async throws -> UInt16 {
        { id in
            try await Task.detached { try ddc.read(vcp: VCPCode.powerMode.rawValue, for: id).current }.value
        }
    }
}

/// Polls VCP 0xD6 and 0x60 of one display and drives `InputWatcherStateMachine`.
public actor InputWatcher {
    public nonisolated let uuid: String
    public let interval: TimeInterval
    private var machine: InputWatcherStateMachine
    private let env: InputWatcherEnvironment
    private var loop: Task<Void, Never>?
    private var lastReadAt: Date?
    private var lastReadError: String?
    private var stopped = false

    public init(uuid: String, policy: InputWatcherPolicy, interval: TimeInterval = 1.0,
                environment: InputWatcherEnvironment) {
        self.uuid = uuid
        self.interval = max(0.2, interval)
        self.machine = InputWatcherStateMachine(policy: policy)
        self.env = environment
    }

    public var phase: WatcherPhase { machine.phase }
    public var isRunning: Bool { loop != nil }

    public func start() {
        guard loop == nil, !stopped else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                await self.env.sleep(self.interval)
            }
        }
    }

    /// Final: returns after an in-flight tick (incl. its action) has finished; no action starts afterwards.
    public func stop() async {
        stopped = true
        let running = loop
        loop = nil
        running?.cancel()
        await running?.value
        await publish()
    }

    /// One poll cycle; public for tests and for an immediate check.
    public func tick() async {
        guard !stopped else { return }
        guard let presence = await env.locate(uuid) else { return }
        let reading = await read(presence.displayID, isConnected: presence.isConnected)
        guard !stopped, !Task.isCancelled else { return }
        lastReadAt = env.now()
        if let action = machine.observe(reading, isConnected: presence.isConnected, at: env.now()) {
            await publish()
            guard !stopped, !Task.isCancelled else {
                machine.actionFinished(action, success: false, at: env.now())
                return
            }
            let ok = await env.perform(action, uuid)
            machine.actionFinished(action, success: ok, at: env.now())
        }
        await publish()
    }

    private static let logger = Logger(subsystem: "de.coding9.screencommander", category: "watcher")

    private func read(_ id: CGDirectDisplayID, isConnected: Bool) async -> WatcherReading {
        var power: UInt16?
        if let readPower = env.readPower { power = try? await readPower(id) }
        let input: Result<UInt16, Error>
        do {
            input = .success(try await env.readInput(id))
        } catch {
            input = .failure(error)
        }
        let reading = Self.classify(power: power, input: input, isConnected: isConnected,
                                    lastInput: machine.lastInput, policy: machine.policy)
        if case .failure(let message) = reading { lastReadError = message } else { lastReadError = nil }
        let powerText = power.map { String($0) } ?? "-"
        let inputText: String
        switch input {
        case .success(let value): inputText = String(format: "0x%02X", value)
        case .failure(let error): inputText = "error \(error)"
        }
        let phaseText = String(describing: machine.phase)
        Self.logger.info(
            "tick connected=\(isConnected) power=\(powerText, privacy: .public) input=\(inputText, privacy: .public) phase=\(phaseText, privacy: .public)")
        return reading
    }

    /// Power mode wins over the input, except while disconnected: a monitor on the Mac input without a signal
    /// (the Mac disabled it) reports standby, the XL2750 even 5 like after the power button. It waits for the
    /// Mac when it reports a DPM standby state (2-4) or when the input just changed from foreign to the Mac;
    /// after the power button 0x60 keeps the last input.
    static func classify(power: UInt16?, input: Result<UInt16, Error>, isConnected: Bool, lastInput: UInt16?,
                         policy: InputWatcherPolicy) -> WatcherReading {
        if let power, !PowerMode.isOn(power) {
            if !isConnected, case .success(let value) = input, policy.isMacInput(value) {
                let switchedToMac = lastInput.map { !policy.isMacInput($0) } == true
                if switchedToMac || !PowerMode.isPowerButtonOff(power) { return .input(value) }
            }
            return .poweredOff(power)
        }
        switch input {
        case .success(let value): return .input(value)
        case .failure(let error): return .failure("\(error)")
        }
    }

    /// Call after every manual action on this display (menu, hotkey, profile).
    public func suspendAfterManualAction() async {
        machine.suspendAfterManualAction(at: env.now())
        await publish()
    }

    public func status() -> InputWatcherStatus {
        InputWatcherStatus(uuid: uuid, phase: machine.phase, lastInput: machine.lastInput, lastReadAt: lastReadAt,
                           lastReadError: lastReadError, isRunning: loop != nil)
    }

    private func publish() async { await env.onUpdate(status()) }
}
