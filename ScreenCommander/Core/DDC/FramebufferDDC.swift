import CoreGraphics
import Foundation
import IOKit
import IOKit.graphics

// MARK: Registry scan (Intel)

extension DDCDisplayMatcher {
    /// Returns (framebuffer entry ID, framebuffer) for every `IOFramebuffer` with an external display and an I2C bus.
    /// Empty on Apple Silicon, where `IOFramebuffer` does not exist.
    static func framebufferI2CPairs() -> [(UInt64, Framebuffer)] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOFramebuffer"), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }

        var result: [(UInt64, Framebuffer)] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard FramebufferI2CBridge.interfaceCount(service) > 0,
                  let info = IODisplayCreateInfoDictionary(service, IOOptionBits(kIODisplayOnlyPreferredName))?
                      .takeRetainedValue() as? [String: Any],
                  let location = info[kIODisplayLocationKey] as? String, !location.isEmpty,
                  !isBuiltInDisplay(at: location)
            else { continue }

            var entryID: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(service, &entryID)
            var fb = Framebuffer(name: framebufferName(service), path: location, backend: .framebufferI2C)
            fb.vendorID = (info[kDisplayVendorID] as? NSNumber)?.uint32Value
            fb.productID = (info[kDisplayProductID] as? NSNumber)?.uint32Value
            fb.serialNumber = (info[kDisplaySerialNumber] as? NSNumber)?.uint32Value
            if let names = info[kDisplayProductName] as? [String: String] {
                fb.productName = names["en_US"] ?? names.values.first
            }
            result.append((entryID, fb))
        }
        return result
    }

    /// Built-in panels are `AppleBacklightDisplay`; they have no DDC.
    private static func isBuiltInDisplay(at path: String) -> Bool {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, path)
        guard entry != 0 else { return false }
        defer { IOObjectRelease(entry) }
        return IOObjectConformsTo(entry, "AppleBacklightDisplay") != 0
    }

    /// e.g. "AppleIntelFramebuffer@1"
    private static func framebufferName(_ service: io_service_t) -> String {
        let name = ioString { IORegistryEntryGetName(service, $0) } ?? "IOFramebuffer"
        guard let location = ioString({ IORegistryEntryGetLocationInPlane(service, kIOServicePlane, $0) }),
              !location.isEmpty else { return name }
        return "\(name)@\(location)"
    }
}

// MARK: Transport (Intel)

/// DDC transport over `IOFramebuffer` I2C. Remembers the last Get-VCP request per framebuffer and replays it
/// inside the combined read transaction, as the IOKit I2C drivers expect request and reply together.
public final class FramebufferI2CTransport: DDCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var buses: [UInt64: Int] = [:]
    private var pendingRequest: [UInt64: [UInt8]] = [:]

    public init() {}

    public var isAvailable: Bool { true }

    public func write(_ data: [UInt8], entry: DDCServiceEntry) throws {
        let status = try withFramebuffer(entry) { fb, bus in
            FramebufferI2CBridge.write(framebuffer: fb, bus: bus, payload: data)
        }
        guard status == kIOReturnSuccess else {
            invalidate(entry)
            throw DDCError.writeFailed(status)
        }
        // A Get-VCP request is answered by the next read; Set-VCP needs no reply.
        lock.withLock {
            if data.count > 1, data[1] == DDCPacket.opGetVCP {
                pendingRequest[entry.proxyEntryID] = data
            } else {
                pendingRequest.removeValue(forKey: entry.proxyEntryID)
            }
        }
    }

    public func read(count: Int, entry: DDCServiceEntry) throws -> [UInt8] {
        let request = lock.withLock { pendingRequest[entry.proxyEntryID] }
        var buffer = [UInt8](repeating: 0, count: count)
        let status = try withFramebuffer(entry) { fb, bus in
            FramebufferI2CBridge.read(framebuffer: fb, bus: bus, payload: request, into: &buffer)
        }
        guard status == kIOReturnSuccess else {
            invalidate(entry)
            throw DDCError.readFailed(status)
        }
        return buffer
    }

    public func reset() {
        lock.withLock {
            buses.removeAll()
            pendingRequest.removeAll()
        }
    }

    public func invalidate(_ entry: DDCServiceEntry) {
        lock.withLock { _ = buses.removeValue(forKey: entry.proxyEntryID) }
    }

    /// Runs `body` with the framebuffer service. Without a known bus, tries every bus and keeps the first that works.
    private func withFramebuffer(_ entry: DDCServiceEntry, _ body: (io_service_t, Int) -> IOReturn) throws -> IOReturn {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(entry.proxyEntryID))
        guard service != 0 else { throw DDCError.serviceCreationFailed(entry.proxyEntryID) }
        defer { IOObjectRelease(service) }

        if let bus = lock.withLock({ buses[entry.proxyEntryID] }) { return body(service, bus) }
        let count = FramebufferI2CBridge.interfaceCount(service)
        guard count > 0 else { throw DDCError.serviceCreationFailed(entry.proxyEntryID) }
        var last: IOReturn = kIOReturnError
        for bus in 0 ..< count {
            last = body(service, bus)
            if last == kIOReturnSuccess {
                lock.withLock { buses[entry.proxyEntryID] = bus }
                return last
            }
        }
        return last
    }
}

// MARK: Routing

/// Default transport: routes each entry to the backend it was discovered with.
public final class SystemDDCTransport: DDCTransport, @unchecked Sendable {
    private let avService: DDCTransport
    private let framebuffer: DDCTransport

    public init(avService: DDCTransport = IOAVTransport(), framebuffer: DDCTransport = FramebufferI2CTransport()) {
        self.avService = avService
        self.framebuffer = framebuffer
    }

    public var isAvailable: Bool { avService.isAvailable || framebuffer.isAvailable }

    private func transport(for entry: DDCServiceEntry) throws -> DDCTransport {
        let t = entry.backend == .framebufferI2C ? framebuffer : avService
        guard t.isAvailable else { throw DDCError.unavailable }
        return t
    }

    public func write(_ data: [UInt8], entry: DDCServiceEntry) throws {
        try transport(for: entry).write(data, entry: entry)
    }

    public func read(count: Int, entry: DDCServiceEntry) throws -> [UInt8] {
        try transport(for: entry).read(count: count, entry: entry)
    }

    public func reset() {
        avService.reset()
        framebuffer.reset()
    }

    public func invalidate(_ entry: DDCServiceEntry) {
        (entry.backend == .framebufferI2C ? framebuffer : avService).invalidate(entry)
    }
}
