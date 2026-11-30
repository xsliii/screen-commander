import CoreGraphics
import XCTest
@testable import ScreenCommanderCore

/// Scriptable I2C transport. `hang` blocks the calling thread until `release()`.
private final class FakeTransport: DDCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    var hang = false
    var replies: [[UInt8]] = []
    private(set) var writes: [[UInt8]] = []
    private(set) var resets = 0

    var isAvailable: Bool { true }

    func write(_ data: [UInt8], entry: DDCServiceEntry) throws {
        if lock.withLock({ hang }) { gate.wait() }
        lock.withLock { writes.append(data) }
    }

    func read(count: Int, entry: DDCServiceEntry) throws -> [UInt8] {
        lock.withLock { replies.isEmpty ? [UInt8](repeating: 0, count: count) : replies.removeFirst() }
    }

    func reset() { lock.withLock { resets += 1 } }

    func setHang(_ value: Bool) { lock.withLock { hang = value } }
    func release(_ n: Int = 8) { for _ in 0 ..< n { gate.signal() } }
    func push(_ reply: [UInt8]) { lock.withLock { replies.append(reply) } }
    var writeLog: [[UInt8]] { lock.withLock { writes } }
}

private func reply(vcp: UInt8, max: UInt16, current: UInt16) -> [UInt8] {
    var bytes: [UInt8] = [0x6E, 0x88, 0x02, 0x00, vcp, 0x00,
                          UInt8(max >> 8), UInt8(max & 0xFF), UInt8(current >> 8), UInt8(current & 0xFF)]
    bytes.append(DDCPacket.checksum(seed: 0x50, bytes))
    return bytes
}

private let entry = DDCServiceEntry(
    proxyEntryID: 42, framebufferName: "dispext2", framebufferPath: "p", edidUUID: nil, productName: "ZOWIE XL LCD",
    vendorID: nil, productID: nil, serialNumber: nil, alphanumericSerial: nil, displayID: 5, matchScore: 10
)

final class DDCServiceTests: XCTestCase {
    private func makeService(_ transport: FakeTransport, timeout: TimeInterval = 0.2,
                             threshold: Int = 2, cooldown: TimeInterval = 30) -> DDCService {
        var o = DDCService.Options()
        o.writeDelay = 0
        o.readDelay = 0
        o.retryDelay = 0
        o.timeout = timeout
        o.breakerThreshold = threshold
        o.breakerCooldown = cooldown
        return DDCService(options: o, transport: transport, scanner: { _ in [entry] })
    }

    func testReadParsesReply() throws {
        let t = FakeTransport()
        t.push(reply(vcp: 0x60, max: 0x11, current: 0x0F))
        let s = makeService(t)
        let r = try s.read(vcp: 0x60, for: 5)
        XCTAssertEqual(r.current, 0x0F)
        XCTAssertEqual(r.max, 0x11)
    }

    func testTransientBadChecksumIsRetried() throws {
        let t = FakeTransport()
        var bad = reply(vcp: 0x60, max: 0x11, current: 0x11)
        bad[10] = 0x00
        t.push(bad)
        t.push(reply(vcp: 0x60, max: 0x11, current: 0x11))
        XCTAssertEqual(try makeService(t).read(vcp: 0x60, for: 5).current, 0x11)
    }

    func testBadChecksumIsTransient() {
        XCTAssertTrue(DDCError.invalidReply(.badChecksum(expected: 1, actual: 0)).isTransient)
        XCTAssertFalse(DDCError.invalidReply(.unsupportedVCP(0x62)).isTransient)
        XCTAssertFalse(DDCError.noService(5).isTransient)
    }

    func testHungCallDoesNotBlockQueue() throws {
        let t = FakeTransport()
        let s = makeService(t, threshold: 5)
        t.setHang(true)
        let started = Date()
        XCTAssertThrowsError(try s.read(vcp: 0x60, for: 5)) { error in
            guard case DDCError.timeout = error else { return XCTFail("\(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
        XCTAssertEqual(s.queueGeneration, 1)
        XCTAssertGreaterThanOrEqual(t.resets, 1)

        // The old queue is still stuck; a new call must run on a fresh queue.
        t.setHang(false)
        t.push(reply(vcp: 0x10, max: 100, current: 40))
        XCTAssertEqual(try s.read(vcp: 0x10, for: 5).current, 40)
        t.release()
    }

    func testCircuitBreakerOpensAfterRepeatedTimeouts() {
        let t = FakeTransport()
        let s = makeService(t, threshold: 2, cooldown: 30)
        t.setHang(true)
        XCTAssertThrowsError(try s.read(vcp: 0x60, for: 5))
        XCTAssertThrowsError(try s.read(vcp: 0x60, for: 5))
        let started = Date()
        XCTAssertThrowsError(try s.read(vcp: 0x60, for: 5)) { error in
            guard case DDCError.circuitOpen = error else { return XCTFail("\(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.05, "open breaker fails fast")
        t.release()
    }

    func testBreakerHalfOpensAfterCooldown() throws {
        let t = FakeTransport()
        let s = makeService(t, threshold: 1, cooldown: 0.1)
        t.setHang(true)
        XCTAssertThrowsError(try s.read(vcp: 0x60, for: 5))
        XCTAssertThrowsError(try s.read(vcp: 0x60, for: 5)) { error in
            guard case DDCError.circuitOpen = error else { return XCTFail("\(error)") }
        }
        Thread.sleep(forTimeInterval: 0.15)
        t.setHang(false)
        t.push(reply(vcp: 0x60, max: 0x11, current: 0x0F))
        XCTAssertEqual(try s.read(vcp: 0x60, for: 5).current, 0x0F)
        t.release()
    }

    func testInputWriteIsNotClampedToReportedMax() throws {
        let t = FakeTransport()
        try makeService(t).write(vcp: 0x60, value: 0x12, for: 5)
        XCTAssertEqual(t.writeLog.last, DDCPacket.setVCPRequest(vcp: 0x60, value: 0x12))
        XCTAssertEqual(VCPCode.inputSource.clamp(0x12, max: 0x11), 0x12)
        XCTAssertEqual(VCPCode.brightness.clamp(150, max: 100), 100)
        XCTAssertEqual(VCPCode.volume.clamp(30, max: nil), 30)
    }

    func testStickyEntryForDisconnectedDisplay() {
        let t = FakeTransport()
        let online = ManagedAtomicBool(true)
        let s = DDCService(options: .init(), transport: t, scanner: { _ in
            var e = entry
            if !online.value { e.displayID = nil }
            return [e]
        })
        XCTAssertEqual(s.refresh().first?.displayID, 5)
        online.value = false
        XCTAssertEqual(s.refresh().first?.displayID, 5, "proxy keeps association while display is disabled")
    }

    func testMissIsCachedAndInvalidated() {
        let t = FakeTransport()
        let scans = Box(0)
        let s = DDCService(options: .init(), transport: t, scanner: { _ in
            scans.mutate { $0 += 1 }
            return [entry]
        })
        XCTAssertNil(s.entry(for: 99))
        XCTAssertNil(s.entry(for: 99))
        XCTAssertEqual(scans.value, 1, "second miss must not rescan")
        XCTAssertNotNil(s.entry(for: 5))
        s.invalidateMisses()
        XCTAssertNil(s.entry(for: 99))
        XCTAssertEqual(scans.value, 2)
        XCTAssertEqual(t.resets, 1, "handles are only dropped when the proxy set changes")
    }

    func testInputLabels() {
        XCTAssertEqual(InputSource.label(0x0F), "DisplayPort")
        XCTAssertEqual(InputSource.label(0x03), "DVI")
        XCTAssertEqual(InputSource.label(0x11), "HDMI 1")
        XCTAssertEqual(InputSource.label(0x12), "HDMI 2")
        XCTAssertEqual(InputSource.label(0x99), "0x99")
        XCTAssertEqual(InputSource.describe(0x03), "DVI 1")
    }

    func testRebuiltProxyIsRediscoveredAfterI2CFailure() throws {
        let t = DeadProxyTransport(dead: 42)
        t.push(reply(vcp: 0x60, max: 0x11, current: 0x11))
        let scans = ScanCounter()
        let rebuilt = DDCServiceEntry(
            proxyEntryID: 43, framebufferName: "dispext2", framebufferPath: "p", edidUUID: nil,
            productName: "ZOWIE XL LCD", vendorID: nil, productID: nil, serialNumber: nil, alphanumericSerial: nil,
            displayID: 5, matchScore: 10)
        var o = DDCService.Options()
        o.writeDelay = 0
        o.readDelay = 0
        o.retryDelay = 0
        let s = DDCService(options: o, transport: t, scanner: { _ in scans.next() == 0 ? [entry] : [rebuilt] })
        XCTAssertEqual(try s.read(vcp: 0x60, for: 5).current, 0x11)
        XCTAssertEqual(s.knownEntries.map(\.proxyEntryID), [43])
    }
}

private final class ManagedAtomicBool: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    init(_ v: Bool) { _value = v }
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }

}

/// Fails every I2C call on the `dead` proxy with MACH_SEND_INVALID_DEST, like a handle to a rebuilt proxy.
private final class DeadProxyTransport: DDCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let dead: UInt64
    private var replies: [[UInt8]] = []
    init(dead: UInt64) { self.dead = dead }
    var isAvailable: Bool { true }
    func write(_ data: [UInt8], entry: DDCServiceEntry) throws {
        if entry.proxyEntryID == dead { throw DDCError.writeFailed(0x10000003) }
    }
    func read(count: Int, entry: DDCServiceEntry) throws -> [UInt8] {
        if entry.proxyEntryID == dead { throw DDCError.readFailed(0x10000003) }
        return lock.withLock { replies.isEmpty ? [UInt8](repeating: 0, count: count) : replies.removeFirst() }
    }
    func reset() {}
    func push(_ reply: [UInt8]) { lock.withLock { replies.append(reply) } }
}

private final class ScanCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { defer { count += 1 }; return count } }
}

final class SystemDDCTransportTests: XCTestCase {
    func testRoutesByBackend() throws {
        let av = FakeTransport()
        let fb = FakeTransport()
        let system = SystemDDCTransport(avService: av, framebuffer: fb)
        var intel = entry
        intel.backend = .framebufferI2C

        try system.write([0x01], entry: entry)
        try system.write([0x02], entry: intel)

        XCTAssertEqual(av.writeLog, [[0x01]])
        XCTAssertEqual(fb.writeLog, [[0x02]])
        XCTAssertEqual(entry.backend, .avService)
    }

    func testResetReachesBothBackends() {
        let av = FakeTransport()
        let fb = FakeTransport()
        SystemDDCTransport(avService: av, framebuffer: fb).reset()
        XCTAssertEqual(av.resets, 1)
        XCTAssertEqual(fb.resets, 1)
    }

    func testFramebufferAddresses() {
        XCTAssertEqual(FramebufferI2CBridge.writeAddress, 0x6E)
        XCTAssertEqual(FramebufferI2CBridge.readAddress, 0x6F)
    }
}
