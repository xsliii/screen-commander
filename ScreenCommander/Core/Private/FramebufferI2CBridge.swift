import Foundation
import IOKit
import IOKit.i2c

/// DDC/CI over the public IOKit framebuffer I2C API (Intel Macs; `IOFramebuffer` does not exist on Apple Silicon).
/// Same approach as ddcctl / MonitorControl's IntelDDC.
enum FramebufferI2CBridge {
    /// 7-bit DDC/CI address 0x37 on the wire: write 0x6E, read 0x6F.
    static let writeAddress = UInt32(DDCPacket.chipAddress) << 1
    static let readAddress = writeAddress | 1
    /// Delay between the request and the reply inside one combined transaction (nanoseconds).
    static let minReplyDelay: UInt64 = 30_000_000

    static func interfaceCount(_ framebuffer: io_service_t) -> Int {
        var count: IOItemCount = 0
        guard IOFBGetI2CInterfaceCount(framebuffer, &count) == kIOReturnSuccess else { return 0 }
        return Int(count)
    }

    /// Writes `[sub-address 0x51] + payload` to 0x6E.
    static func write(framebuffer: io_service_t, bus: Int, payload: [UInt8]) -> IOReturn {
        var send = [DDCPacket.hostAddress] + payload
        return send.withUnsafeMutableBytes { raw in
            var request = IOI2CRequest()
            request.commFlags = 0
            request.sendAddress = writeAddress
            request.sendTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
            request.sendBuffer = vm_address_t(bitPattern: raw.baseAddress)
            request.sendBytes = UInt32(raw.count)
            request.replyTransactionType = IOOptionBits(kIOI2CNoTransactionType)
            request.replyBytes = 0
            return perform(&request, framebuffer: framebuffer, bus: bus)
        }
    }

    /// Sends `payload` (if any) and reads `buffer.count` bytes from 0x6F in one transaction.
    static func read(framebuffer: io_service_t, bus: Int, payload: [UInt8]?, into buffer: inout [UInt8]) -> IOReturn {
        var send = payload.map { [DDCPacket.hostAddress] + $0 } ?? []
        return send.withUnsafeMutableBytes { sendRaw in
            buffer.withUnsafeMutableBytes { replyRaw in
                var request = IOI2CRequest()
                request.commFlags = 0
                if sendRaw.count > 0 {
                    request.sendAddress = writeAddress
                    request.sendTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
                    request.sendBuffer = vm_address_t(bitPattern: sendRaw.baseAddress)
                    request.sendBytes = UInt32(sendRaw.count)
                    request.minReplyDelay = minReplyDelay
                } else {
                    request.sendTransactionType = IOOptionBits(kIOI2CNoTransactionType)
                }
                request.replyAddress = readAddress
                request.replySubAddress = DDCPacket.hostAddress
                request.replyTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
                request.replyBuffer = vm_address_t(bitPattern: replyRaw.baseAddress)
                request.replyBytes = UInt32(replyRaw.count)
                return perform(&request, framebuffer: framebuffer, bus: bus)
            }
        }
    }

    private static func perform(_ request: inout IOI2CRequest, framebuffer: io_service_t, bus: Int) -> IOReturn {
        var interface: io_service_t = 0
        var status = IOFBCopyI2CInterfaceForBus(framebuffer, IOOptionBits(bus), &interface)
        guard status == kIOReturnSuccess else { return status }
        defer { IOObjectRelease(interface) }

        var connect: IOI2CConnectRef?
        status = IOI2CInterfaceOpen(interface, 0, &connect)
        guard status == kIOReturnSuccess, let connect else { return status == kIOReturnSuccess ? kIOReturnError : status }
        defer { IOI2CInterfaceClose(connect, 0) }

        status = IOI2CSendRequest(connect, 0, &request)
        guard status == kIOReturnSuccess else { return status }
        return request.result
    }
}
