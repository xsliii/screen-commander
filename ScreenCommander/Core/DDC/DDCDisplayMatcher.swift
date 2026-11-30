import CoreGraphics
import Foundation
import IOKit

/// How a DDC entry is reached.
public enum DDCBackend: String, Sendable, Hashable {
    /// Apple Silicon: private `IOAVService` on a `DCPAVServiceProxy`.
    case avService
    /// Intel: public IOKit I2C interface of an `IOFramebuffer`.
    case framebufferI2C
}

/// An external DDC endpoint (Apple Silicon proxy or Intel framebuffer) plus the framebuffer it belongs to.
public struct DDCServiceEntry: Sendable, Hashable {
    /// Registry entry ID of the `DCPAVServiceProxy` (Apple Silicon) or the `IOFramebuffer` (Intel).
    public let proxyEntryID: UInt64
    /// e.g. "dispext2"
    public let framebufferName: String
    /// IOService plane path of the framebuffer; equals CoreDisplay's `IODisplayLocation`.
    public let framebufferPath: String
    public let edidUUID: String?
    public let productName: String?
    public let vendorID: UInt32?
    public let productID: UInt32?
    public let serialNumber: UInt32?
    public let alphanumericSerial: String?
    /// Matched CGDisplay, nil if no online display scored > 0.
    public internal(set) var displayID: CGDirectDisplayID?
    public internal(set) var matchScore: Int
    public internal(set) var backend: DDCBackend = .avService

    public var displayName: String { productName ?? framebufferName }
}

/// Walks the IORegistry and maps external DDC services to CGDirectDisplayIDs
/// (approach of MonitorControl's Arm64DDC, with dispextN name pairing).
/// Identity of a display that is not online (e.g. disconnected in macOS) but whose DDC proxy may still exist.
public struct DDCDisplayHint: Sendable, Hashable {
    public var id: CGDirectDisplayID
    public var productName: String?
    public var vendor: UInt32
    public var model: UInt32
    public var serial: UInt32

    public init(id: CGDirectDisplayID, productName: String?, vendor: UInt32, model: UInt32, serial: UInt32) {
        self.id = id
        self.productName = productName
        self.vendor = vendor
        self.model = model
        self.serial = serial
    }
}

public enum DDCDisplayMatcher {
    static let framebufferClasses: Set<String> = ["IOMobileFramebufferShim", "AppleCLCD2"]
    static let proxyClass = "DCPAVServiceProxy"

    /// Framebuffer facts as read from the registry.
    struct Framebuffer: Sendable, Equatable {
        var name: String
        var path: String
        var edidUUID: String?
        var productName: String?
        var vendorID: UInt32?
        var productID: UInt32?
        var serialNumber: UInt32?
        var alphanumericSerial: String?
        var backend: DDCBackend = .avService
    }

    /// Display facts used for scoring (from CoreDisplay or public CG calls).
    struct DisplayFacts: Sendable, Equatable {
        var id: CGDirectDisplayID
        var location: String?
        var productName: String?
        var vendorID: UInt32
        var productID: UInt32
        var serialNumber: UInt32
    }

    /// Scans the registry. `displays` defaults to all online CG displays.
    public static func scan(displays: [CGDirectDisplayID]? = nil, hints: [DDCDisplayHint] = []) -> [DDCServiceEntry] {
        let pairs = registryPairs() + framebufferI2CPairs()
        let ids = displays ?? onlineDisplays()
        var facts = ids.map(displayFacts(for:))
        for hint in hints where !ids.contains(hint.id) {
            facts.append(DisplayFacts(id: hint.id, location: nil, productName: hint.productName,
                                      vendorID: hint.vendor, productID: hint.model, serialNumber: hint.serial))
        }
        return assign(pairs: pairs, displays: facts)
    }

    // MARK: Registry walk

    /// Returns (proxy entry ID, framebuffer) for every external DCPAVServiceProxy.
    static func registryPairs() -> [(UInt64, Framebuffer)] {
        var iterator: io_iterator_t = 0
        guard IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane,
                                       IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }

        var framebuffers: [String: Framebuffer] = [:]
        var lastFramebuffer: Framebuffer?
        var result: [(UInt64, Framebuffer)] = []

        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let cls = ioString({ IOObjectGetClass(entry, $0) }) else { continue }

            if framebufferClasses.contains(cls) {
                let fb = readFramebuffer(entry)
                framebuffers[fb.name] = fb
                lastFramebuffer = fb
            } else if cls == proxyClass {
                guard (property(entry, "Location") as? String) == "External" else { continue }
                var entryID: UInt64 = 0
                IORegistryEntryGetRegistryEntryID(entry, &entryID)
                // Parent is an AFK endpoint named "dispextN:dcpav-service-epic:0".
                let owner = parentName(entry)?.split(separator: ":").first.map(String.init)
                if let owner, let fb = framebuffers[owner] {
                    result.append((entryID, fb))
                } else if let fb = lastFramebuffer {
                    result.append((entryID, fb))
                }
            }
        }
        return result
    }

    private static func readFramebuffer(_ entry: io_registry_entry_t) -> Framebuffer {
        let path = ioString({ IORegistryEntryGetPath(entry, kIOServicePlane, $0) }, capacity: 512) ?? ""
        var fb = Framebuffer(name: parentName(entry) ?? path, path: path)
        fb.edidUUID = property(entry, "EDID UUID") as? String
        if let attrs = property(entry, "DisplayAttributes") as? [String: Any],
           let product = attrs["ProductAttributes"] as? [String: Any] {
            fb.productName = product["ProductName"] as? String
            fb.vendorID = (product["LegacyManufacturerID"] as? NSNumber)?.uint32Value
            fb.productID = (product["ProductID"] as? NSNumber)?.uint32Value
            fb.serialNumber = (product["SerialNumber"] as? NSNumber)?.uint32Value
            fb.alphanumericSerial = product["AlphanumericSerialNumber"] as? String
        }
        if fb.vendorID == nil, fb.productID == nil, let uuid = fb.edidUUID {
            (fb.vendorID, fb.productID) = vendorProduct(fromEDIDUUID: uuid)
        }
        return fb
    }

    /// EDID UUID starts with the raw EDID vendor (big endian) and product (little endian) bytes.
    static func vendorProduct(fromEDIDUUID uuid: String) -> (UInt32?, UInt32?) {
        let hex = uuid.replacingOccurrences(of: "-", with: "")
        guard hex.count >= 8,
              let vendor = UInt32(hex.prefix(4), radix: 16),
              let raw = UInt32(hex.dropFirst(4).prefix(4), radix: 16) else { return (nil, nil) }
        let product = ((raw & 0xFF) << 8) | (raw >> 8)
        return (vendor, product)
    }

    // MARK: Matching

    static func score(_ fb: Framebuffer, _ display: DisplayFacts) -> Int {
        var score = 0
        if let location = display.location, !location.isEmpty, location == fb.path { score += 10 }
        if let v = fb.vendorID, v != 0, v == display.vendorID { score += 1 }
        if let p = fb.productID, p != 0, p == display.productID { score += 1 }
        if let s = fb.serialNumber, s != 0, s == display.serialNumber { score += 1 }
        if let a = fb.productName, let b = display.productName, a.caseInsensitiveCompare(b) == .orderedSame { score += 1 }
        return score
    }

    /// Greedy unique assignment by descending score.
    static func assign(pairs: [(UInt64, Framebuffer)], displays: [DisplayFacts]) -> [DDCServiceEntry] {
        var entries = pairs.map { id, fb in
            DDCServiceEntry(
                proxyEntryID: id, framebufferName: fb.name, framebufferPath: fb.path,
                edidUUID: fb.edidUUID, productName: fb.productName, vendorID: fb.vendorID,
                productID: fb.productID, serialNumber: fb.serialNumber,
                alphanumericSerial: fb.alphanumericSerial, displayID: nil, matchScore: 0, backend: fb.backend
            )
        }
        var candidates: [(entry: Int, display: CGDirectDisplayID, score: Int)] = []
        for (i, pair) in pairs.enumerated() {
            for d in displays {
                let s = score(pair.1, d)
                if s > 0 { candidates.append((i, d.id, s)) }
            }
        }
        candidates.sort { $0.score > $1.score }
        var usedDisplays = Set<CGDirectDisplayID>()
        for c in candidates where entries[c.entry].displayID == nil && !usedDisplays.contains(c.display) {
            entries[c.entry].displayID = c.display
            entries[c.entry].matchScore = c.score
            usedDisplays.insert(c.display)
        }
        return entries
    }

    // MARK: Display facts

    static func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    static func displayFacts(for id: CGDirectDisplayID) -> DisplayFacts {
        var facts = DisplayFacts(
            id: id, location: nil, productName: nil,
            vendorID: CGDisplayVendorNumber(id), productID: CGDisplayModelNumber(id),
            serialNumber: CGDisplaySerialNumber(id)
        )
        if let info = infoDictionary(for: id) {
            facts.location = info["IODisplayLocation"] as? String
            if let names = info["DisplayProductName"] as? [String: String] {
                facts.productName = names["en_US"] ?? names.values.first
            }
        }
        return facts
    }

    private typealias CreateInfoFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?

    private struct InfoSymbol: @unchecked Sendable { let fn: CreateInfoFn? }

    private static let createInfo: InfoSymbol = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
              let sym = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary") else { return InfoSymbol(fn: nil) }
        return InfoSymbol(fn: unsafeBitCast(sym, to: CreateInfoFn.self))
    }()

    private static func infoDictionary(for id: CGDirectDisplayID) -> [String: Any]? {
        createInfo.fn?(id)?.takeRetainedValue() as? [String: Any]
    }

    // MARK: IOKit helpers

    static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func parentName(_ entry: io_registry_entry_t) -> String? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(parent) }
        return ioString { IORegistryEntryGetName(parent, $0) }
    }

    static func ioString(_ body: (UnsafeMutablePointer<CChar>) -> kern_return_t, capacity: Int = 128) -> String? {
        var buffer = [CChar](repeating: 0, count: capacity)
        return buffer.withUnsafeMutableBufferPointer { ptr in
            body(ptr.baseAddress!) == KERN_SUCCESS ? String(cString: ptr.baseAddress!) : nil
        }
    }
}
