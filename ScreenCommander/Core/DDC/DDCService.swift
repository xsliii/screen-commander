import CoreGraphics
import Foundation
import IOKit

public enum DDCError: Error, Sendable, CustomStringConvertible {
    case unavailable
    case noService(CGDirectDisplayID)
    case serviceCreationFailed(UInt64)
    case writeFailed(IOReturn)
    case readFailed(IOReturn)
    case invalidReply(DDCPacket.ParseError)
    case timeout
    case circuitOpen(retryAfter: TimeInterval)

    public var description: String {
        switch self {
        case .unavailable: "no DDC/I2C API available"
        case .noService(let id): "no external DDC service for display \(id)"
        case .serviceCreationFailed(let id): String(format: "could not open DDC service for entry 0x%llx", id)
        case .writeFailed(let r): String(format: "I2C write failed (0x%08X)", r)
        case .readFailed(let r): String(format: "I2C read failed (0x%08X)", r)
        case .invalidReply(let e): "invalid reply: \(e)"
        case .timeout: "DDC operation timed out"
        case .circuitOpen(let s): String(format: "DDC paused after repeated timeouts (retry in %.1fs)", s)
        }
    }

    /// Errors that are expected briefly while the monitor switches inputs; not a state change.
    public var isTransient: Bool {
        switch self {
        case .invalidReply(.badChecksum), .invalidReply(.allZero), .invalidReply(.tooShort),
             .readFailed, .writeFailed, .timeout, .circuitOpen:
            true
        default:
            false
        }
    }
}

/// Raw I2C access for one DDC proxy. Implementations may block; `DDCService` bounds them with a timeout.
public protocol DDCTransport: Sendable {
    var isAvailable: Bool { get }
    func write(_ data: [UInt8], entry: DDCServiceEntry) throws
    func read(count: Int, entry: DDCServiceEntry) throws -> [UInt8]
    /// Drop cached handles (called after a hung call or a rescan).
    func reset()
    /// Drop the cached handle of one proxy (called after a failed I2C call).
    func invalidate(_ entry: DDCServiceEntry)
}

extension DDCTransport {
    public func invalidate(_ entry: DDCServiceEntry) { reset() }
}

public final class IOAVTransport: DDCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var services: [UInt64: IOAVService] = [:]

    public init() {}

    public var isAvailable: Bool { IOAVServiceBridge.isAvailable }

    public func write(_ data: [UInt8], entry: DDCServiceEntry) throws {
        let status = IOAVServiceBridge.writeI2C(try service(for: entry), chip: UInt32(DDCPacket.chipAddress),
                                                offset: UInt32(DDCPacket.hostAddress), data: data)
        guard status == kIOReturnSuccess else {
            invalidate(entry)
            throw DDCError.writeFailed(status)
        }
    }

    public func read(count: Int, entry: DDCServiceEntry) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        let status = IOAVServiceBridge.readI2C(try service(for: entry), chip: UInt32(DDCPacket.chipAddress),
                                               offset: UInt32(DDCPacket.hostAddress), into: &buffer)
        guard status == kIOReturnSuccess else {
            invalidate(entry)
            throw DDCError.readFailed(status)
        }
        return buffer
    }

    public func reset() {
        lock.withLock { services.removeAll() }
    }

    /// A failed call may come from a dead handle (MACH_SEND_INVALID_DEST after the proxy was rebuilt).
    public func invalidate(_ entry: DDCServiceEntry) {
        lock.withLock { _ = services.removeValue(forKey: entry.proxyEntryID) }
    }

    private func service(for entry: DDCServiceEntry) throws -> IOAVService {
        if let cached = lock.withLock({ services[entry.proxyEntryID] }) { return cached }
        let ioEntry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(entry.proxyEntryID))
        guard ioEntry != 0 else { throw DDCError.serviceCreationFailed(entry.proxyEntryID) }
        defer { IOObjectRelease(ioEntry) }
        guard let service = IOAVServiceBridge.createService(for: ioEntry) else {
            throw DDCError.serviceCreationFailed(entry.proxyEntryID)
        }
        lock.withLock { services[entry.proxyEntryID] = service }
        return service
    }
}

public final class DDCService: DDCControlling, @unchecked Sendable {
    public struct Options: Sendable {
        public var writeCycles = 2
        public var writeDelay: TimeInterval = 0.010
        public var readDelay: TimeInterval = 0.050
        public var retries = 4
        public var retryDelay: TimeInterval = 0.020
        public var timeout: TimeInterval = 3.0
        /// Consecutive timeouts after which calls fail fast for `breakerCooldown`.
        public var breakerThreshold = 2
        public var breakerCooldown: TimeInterval = 10.0
        public var readRequestSeed: UInt8 = DDCPacket.destinationAddress
        public init() {}
    }

    public typealias Scanner = @Sendable (_ hints: [DDCDisplayHint]) -> [DDCServiceEntry]

    public let options: Options
    private let transport: DDCTransport
    private let scanner: Scanner
    private let lock = NSLock()
    private var entries: [DDCServiceEntry] = []
    private var hints: [DDCDisplayHint] = []
    private var stickyDisplay: [UInt64: CGDirectDisplayID] = [:]
    private var queue: DispatchQueue
    private var generation = 0
    private var consecutiveTimeouts = 0
    private var openUntil: Date?
    /// Displays without a matchable proxy: no rescan until the date (a rescan walks the IORegistry).
    private var misses: [CGDirectDisplayID: Date] = [:]
    private let missTTL: TimeInterval = 5
    /// Last rescan after an I2C failure per display; limits registry walks while a monitor is unreachable.
    private var recoveries: [CGDirectDisplayID: Date] = [:]
    private let recoveryInterval: TimeInterval = 2

    public init(
        options: Options = Options(),
        transport: DDCTransport = SystemDDCTransport(),
        scanner: @escaping Scanner = { DDCDisplayMatcher.scan(hints: $0) }
    ) {
        self.options = options
        self.transport = transport
        self.scanner = scanner
        self.queue = Self.makeQueue(0)
    }

    private static func makeQueue(_ generation: Int) -> DispatchQueue {
        DispatchQueue(label: "de.coding9.screencommander.ddc.\(generation)")
    }

    /// Number of times the I2C queue was abandoned because a call hung.
    public var queueGeneration: Int { lock.withLock { generation } }

    /// Displays that are offline in macOS but whose DDC proxy should still be matched.
    public func setOfflineHints(_ hints: [DDCDisplayHint]) {
        lock.withLock {
            guard self.hints != hints else { return }
            self.hints = hints
            misses.removeAll()
        }
    }

    /// Forget cached "no proxy" results (after a display reconfiguration).
    public func invalidateMisses() {
        lock.withLock { misses.removeAll() }
    }

    @discardableResult
    public func refresh(displays: [CGDirectDisplayID]? = nil) -> [DDCServiceEntry] {
        let currentHints = lock.withLock { hints }
        var scanned = displays.map { DDCDisplayMatcher.scan(displays: $0, hints: currentHints) } ?? scanner(currentHints)
        let proxiesChanged = lock.withLock { () -> Bool in
            let changed = Set(entries.map(\.proxyEntryID)) != Set(scanned.map(\.proxyEntryID))
            // A proxy keeps its display association while the display is disabled in macOS.
            var used = Set(scanned.compactMap(\.displayID))
            for i in scanned.indices where scanned[i].displayID == nil {
                if let id = stickyDisplay[scanned[i].proxyEntryID], !used.contains(id) {
                    scanned[i].displayID = id
                    used.insert(id)
                }
            }
            for e in scanned {
                if let id = e.displayID { stickyDisplay[e.proxyEntryID] = id }
            }
            entries = scanned
            misses.removeAll()
            return changed
        }
        // Keep working handles unless the proxy set changed.
        if proxiesChanged { transport.reset() }
        return scanned
    }

    public var knownEntries: [DDCServiceEntry] { lock.withLock { entries } }

    public func entry(for displayID: CGDirectDisplayID) -> DDCServiceEntry? {
        if let hit = knownEntries.first(where: { $0.displayID == displayID }) { return hit }
        if let until = lock.withLock({ misses[displayID] }), until > Date() { return nil }
        let found = refresh().first(where: { $0.displayID == displayID })
        if found == nil { lock.withLock { misses[displayID] = Date().addingTimeInterval(missTTL) } }
        return found
    }

    public func read(vcp: UInt8, for displayID: CGDirectDisplayID) throws -> (current: UInt16, max: UInt16) {
        try withRecovery(displayID) { try self.read(vcp: vcp, entry: $0) }
    }

    public func write(vcp: UInt8, value: UInt16, for displayID: CGDirectDisplayID) throws {
        try withRecovery(displayID) { try self.write(vcp: vcp, value: value, entry: $0) }
    }

    /// Apple Silicon: macOS rebuilds a monitor's DCPAVServiceProxy (new registry ID) after a power cycle or link retrain;
    /// the cached entry then fails with I2C errors forever. On such a failure rescan and retry once.
    private func withRecovery<T>(_ displayID: CGDirectDisplayID, _ body: (DDCServiceEntry) throws -> T) throws -> T {
        guard let entry = entry(for: displayID) else { throw DDCError.noService(displayID) }
        do {
            return try body(entry)
        } catch let error as DDCError {
            switch error {
            case .writeFailed, .readFailed, .serviceCreationFailed: break
            default: throw error
            }
            let due = lock.withLock { () -> Bool in
                if let last = recoveries[displayID], Date().timeIntervalSince(last) < recoveryInterval { return false }
                recoveries[displayID] = Date()
                return true
            }
            guard due, let fresh = refresh().first(where: { $0.displayID == displayID }),
                  fresh.proxyEntryID != entry.proxyEntryID else { throw error }
            return try body(fresh)
        }
    }

    public func read(vcp: UInt8, entry: DDCServiceEntry) throws -> (current: UInt16, max: UInt16) {
        let reply = try perform { [self] in try self.readSync(vcp: vcp, entry: entry) }
        return (reply.current, reply.max)
    }

    /// Writes the value as-is. Callers clamp continuous controls (see `VCPCode.clamp`); input source is never clamped.
    public func write(vcp: UInt8, value: UInt16, entry: DDCServiceEntry) throws {
        try perform { [self] in try self.writeSync(vcp: vcp, value: value, entry: entry) }
    }

    /// Runs `work` on the serial I2C queue. If it does not finish within `timeout`, the queue is abandoned
    /// (the hung call keeps its thread) and later calls use a fresh queue and fresh service handles.
    private func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) throws -> T {
        guard transport.isAvailable else { throw DDCError.unavailable }
        let (queue, gen) = try lock.withLock { () throws -> (DispatchQueue, Int) in
            if let until = openUntil {
                let remaining = until.timeIntervalSinceNow
                if remaining > 0 { throw DDCError.circuitOpen(retryAfter: remaining) }
                openUntil = nil
            }
            return (self.queue, generation)
        }
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        queue.async {
            box.set(Result { try work() })
            done.signal()
        }
        guard done.wait(timeout: .now() + options.timeout) == .success else {
            lock.withLock {
                guard generation == gen else { return }
                generation += 1
                self.queue = Self.makeQueue(generation)
                consecutiveTimeouts += 1
                if consecutiveTimeouts >= max(1, options.breakerThreshold) {
                    openUntil = Date().addingTimeInterval(options.breakerCooldown)
                }
            }
            transport.reset()
            throw DDCError.timeout
        }
        lock.withLock { consecutiveTimeouts = 0 }
        return try box.get()!.get()
    }

    private func sendRequest(_ packet: [UInt8], entry: DDCServiceEntry) throws {
        var lastError: Error = DDCError.writeFailed(kIOReturnError)
        var anySuccess = false
        for _ in 0 ..< max(1, options.writeCycles) {
            Thread.sleep(forTimeInterval: options.writeDelay)
            do {
                try transport.write(packet, entry: entry)
                anySuccess = true
            } catch {
                lastError = error
            }
        }
        if !anySuccess { throw lastError }
    }

    private func readSync(vcp: UInt8, entry: DDCServiceEntry) throws -> DDCPacket.VCPReply {
        let request = DDCPacket.getVCPRequest(vcp: vcp, seed: options.readRequestSeed)
        var lastError: DDCError = .timeout
        for attempt in 0 ..< max(1, options.retries) {
            if attempt > 0 { Thread.sleep(forTimeInterval: options.retryDelay) }
            do {
                try sendRequest(request, entry: entry)
                Thread.sleep(forTimeInterval: options.readDelay)
                let reply = try transport.read(count: DDCPacket.replyLength, entry: entry)
                do {
                    return try DDCPacket.parseVCPReply(reply, expectedVCP: vcp)
                } catch {
                    throw DDCError.invalidReply(error)
                }
            } catch let error as DDCError {
                if case .invalidReply(.unsupportedVCP) = error { throw error }
                if case .serviceCreationFailed = error { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    private func writeSync(vcp: UInt8, value: UInt16, entry: DDCServiceEntry) throws {
        try sendRequest(DDCPacket.setVCPRequest(vcp: vcp, value: value), entry: entry)
    }
}

private final class ResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<T, Error>?
    func set(_ v: Result<T, Error>) { lock.withLock { value = v } }
    func get() -> Result<T, Error>? { lock.withLock { value } }
}
