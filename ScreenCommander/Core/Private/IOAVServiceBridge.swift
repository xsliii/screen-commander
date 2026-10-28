import Foundation
import IOKit

/// dlsym wrapper for the private IOAVService I2C API (Apple Silicon DCP).
/// No hard link: missing symbols surface as `isAvailable == false`.
enum IOAVServiceBridge {
    private typealias CreateWithServiceFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias ReadI2CFn = @convention(c) (UnsafeRawPointer, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias WriteI2CFn = @convention(c) (UnsafeRawPointer, UInt32, UInt32, UnsafeRawPointer, UInt32) -> IOReturn

    private struct Symbols: @unchecked Sendable {
        let create: CreateWithServiceFn
        let read: ReadI2CFn
        let write: WriteI2CFn
    }

    private static let symbols: Symbols? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let create = dlsym(handle, "IOAVServiceCreateWithService"),
              let read = dlsym(handle, "IOAVServiceReadI2C"),
              let write = dlsym(handle, "IOAVServiceWriteI2C") else { return nil }
        return Symbols(
            create: unsafeBitCast(create, to: CreateWithServiceFn.self),
            read: unsafeBitCast(read, to: ReadI2CFn.self),
            write: unsafeBitCast(write, to: WriteI2CFn.self)
        )
    }()

    static var isAvailable: Bool { symbols != nil }

    /// Creates an IOAVService for a `DCPAVServiceProxy` registry entry (+1 retained, owned by ARC).
    static func createService(for entry: io_service_t) -> IOAVService? {
        guard let symbols, let ref = symbols.create(kCFAllocatorDefault, entry)?.takeRetainedValue() else { return nil }
        return IOAVService(ref: ref)
    }

    static func readI2C(_ service: IOAVService, chip: UInt32, offset: UInt32, into buffer: inout [UInt8]) -> IOReturn {
        guard let symbols else { return kIOReturnUnsupported }
        let count = UInt32(buffer.count)
        return withExtendedLifetime(service.ref) {
            buffer.withUnsafeMutableBytes { raw in
                symbols.read(service.pointer, chip, offset, raw.baseAddress!, count)
            }
        }
    }

    static func writeI2C(_ service: IOAVService, chip: UInt32, offset: UInt32, data: [UInt8]) -> IOReturn {
        guard let symbols else { return kIOReturnUnsupported }
        return withExtendedLifetime(service.ref) {
            data.withUnsafeBytes { raw in
                symbols.write(service.pointer, chip, offset, raw.baseAddress!, UInt32(data.count))
            }
        }
    }
}

/// Owned IOAVServiceRef. Only used on DDCService's serial queue.
final class IOAVService: @unchecked Sendable {
    let ref: CFTypeRef
    init(ref: CFTypeRef) { self.ref = ref }
    var pointer: UnsafeRawPointer { UnsafeRawPointer(Unmanaged.passUnretained(ref).toOpaque()) }
}
