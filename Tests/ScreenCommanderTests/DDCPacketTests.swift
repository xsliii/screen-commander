import XCTest
@testable import ScreenCommanderCore

final class DDCPacketTests: XCTestCase {
    func testChecksumIsXor() {
        XCTAssertEqual(DDCPacket.checksum(seed: 0, [0x01, 0x02, 0x04]), 0x07)
        XCTAssertEqual(DDCPacket.checksum(seed: 0x6E, [UInt8]()), 0x6E)
        XCTAssertEqual(DDCPacket.requestSeed, 0x3F)
    }

    func testGetVCPRequestDefaultSeed() {
        // 0x6E ^ 0x82 ^ 0x01 ^ 0x60 = 0x8D
        XCTAssertEqual(DDCPacket.getVCPRequest(vcp: 0x60), [0x82, 0x01, 0x60, 0x8D])
    }

    func testGetVCPRequestSpecSeed() {
        // 0x6E ^ 0x51 ^ 0x82 ^ 0x01 ^ 0x10 = 0xAC
        XCTAssertEqual(DDCPacket.getVCPRequest(vcp: 0x10, seed: DDCPacket.requestSeed), [0x82, 0x01, 0x10, 0xAC])
    }

    func testSetVCPRequest() {
        let packet = DDCPacket.setVCPRequest(vcp: 0x10, value: 0x0132)
        XCTAssertEqual(Array(packet.prefix(5)), [0x84, 0x03, 0x10, 0x01, 0x32])
        XCTAssertEqual(packet[5], 0x6E ^ 0x51 ^ 0x84 ^ 0x03 ^ 0x10 ^ 0x01 ^ 0x32)
        XCTAssertEqual(packet.count, 6)
    }

    private func reply(vcp: UInt8, result: UInt8 = 0, max: UInt16, current: UInt16, opcode: UInt8 = 0x02) -> [UInt8] {
        var bytes: [UInt8] = [0x6E, 0x88, opcode, result, vcp, 0x00,
                              UInt8(max >> 8), UInt8(max & 0xFF), UInt8(current >> 8), UInt8(current & 0xFF)]
        bytes.append(DDCPacket.checksum(seed: 0x50, bytes))
        return bytes
    }

    func testParseValidReply() throws {
        let parsed = try DDCPacket.parseVCPReply(reply(vcp: 0x10, max: 100, current: 42), expectedVCP: 0x10)
        XCTAssertEqual(parsed, .init(vcp: 0x10, type: 0, current: 42, max: 100))
    }

    func testParseInputSourceReply() throws {
        let parsed = try DDCPacket.parseVCPReply(reply(vcp: 0x60, max: 0x12, current: 0x0F), expectedVCP: 0x60)
        XCTAssertEqual(parsed.current, 0x0F)
        XCTAssertEqual(InputSource(vcpValue: parsed.current), .displayPort1)
    }

    func testParseRejectsBadChecksum() {
        var bytes = reply(vcp: 0x10, max: 100, current: 42)
        bytes[10] ^= 0xFF
        XCTAssertThrowsError(try DDCPacket.parseVCPReply(bytes, expectedVCP: 0x10)) { error in
            guard case DDCPacket.ParseError.badChecksum = error else { return XCTFail("\(error)") }
        }
    }

    func testParseRejectsShortAndEmpty() {
        XCTAssertThrowsError(try DDCPacket.parseVCPReply([0x6E, 0x88], expectedVCP: 0x10)) { error in
            XCTAssertEqual(error as? DDCPacket.ParseError, .tooShort(2))
        }
        XCTAssertThrowsError(try DDCPacket.parseVCPReply([UInt8](repeating: 0, count: 11), expectedVCP: 0x10)) { error in
            XCTAssertEqual(error as? DDCPacket.ParseError, .allZero)
        }
    }

    func testParseRejectsUnsupportedAndMismatch() {
        XCTAssertThrowsError(try DDCPacket.parseVCPReply(reply(vcp: 0x62, result: 1, max: 0, current: 0), expectedVCP: 0x62)) { error in
            XCTAssertEqual(error as? DDCPacket.ParseError, .unsupportedVCP(0x62))
        }
        XCTAssertThrowsError(try DDCPacket.parseVCPReply(reply(vcp: 0x10, max: 100, current: 1), expectedVCP: 0x60)) { error in
            XCTAssertEqual(error as? DDCPacket.ParseError, .vcpMismatch(expected: 0x60, actual: 0x10))
        }
        XCTAssertThrowsError(try DDCPacket.parseVCPReply(reply(vcp: 0x10, max: 100, current: 1, opcode: 0x07), expectedVCP: 0x10)) { error in
            XCTAssertEqual(error as? DDCPacket.ParseError, .badOpcode(0x07))
        }
    }

    func testInputSourceMapping() {
        XCTAssertEqual(InputSource(vcpValue: 0x0F), .displayPort1)
        XCTAssertEqual(InputSource(vcpValue: 0x10), .displayPort2)
        XCTAssertEqual(InputSource(vcpValue: 0x11), .hdmi1)
        XCTAssertEqual(InputSource(vcpValue: 0x12), .hdmi2)
        XCTAssertEqual(InputSource(vcpValue: 0x0111), .hdmi1, "high byte must be ignored")
        XCTAssertNil(InputSource(vcpValue: 0x99))
        XCTAssertEqual(InputSource.describe(0x99), "unknown (0x0099)")
    }

    func testEDIDUUIDVendorProduct() {
        let (v, p) = DDCDisplayMatcher.vendorProduct(fromEDIDUUID: "09D14D7F-0000-0000-2F1A-0104A53C2278")
        XCTAssertEqual(v, 0x09D1)
        XCTAssertEqual(p, 32589)
    }

    func testMatcherSeparatesTwoDisplays() {
        typealias FB = DDCDisplayMatcher.Framebuffer
        let zowie = FB(name: "dispext2", path: "IOService:/x/dispext2@8C000000/IOMobileFramebufferShim",
                       edidUUID: nil, productName: "ZOWIE XL LCD", vendorID: 2513, productID: 32589, serialNumber: 21573)
        let dell = FB(name: "dispext1", path: "IOService:/x/dispext1@14000000/IOMobileFramebufferShim",
                      edidUUID: nil, productName: "DELL U2719D", vendorID: 4268, productID: 16730, serialNumber: 892744023)
        let displays = [
            DDCDisplayMatcher.DisplayFacts(id: 3, location: dell.path, productName: "DELL U2719D",
                                           vendorID: 4268, productID: 16730, serialNumber: 892744023),
            DDCDisplayMatcher.DisplayFacts(id: 5, location: zowie.path, productName: "ZOWIE XL LCD",
                                           vendorID: 2513, productID: 32589, serialNumber: 21573),
        ]
        let entries = DDCDisplayMatcher.assign(pairs: [(100, dell), (200, zowie)], displays: displays)
        XCTAssertEqual(entries.first { $0.proxyEntryID == 200 }?.displayID, 5)
        XCTAssertEqual(entries.first { $0.proxyEntryID == 100 }?.displayID, 3)
        XCTAssertEqual(entries.first { $0.proxyEntryID == 200 }?.matchScore, 14)
    }

    func testMatcherIdenticalModelsUseLocation() {
        typealias FB = DDCDisplayMatcher.Framebuffer
        let a = FB(name: "dispext1", path: "A", productName: "X", vendorID: 1, productID: 2, serialNumber: 0)
        let b = FB(name: "dispext2", path: "B", productName: "X", vendorID: 1, productID: 2, serialNumber: 0)
        let displays = [
            DDCDisplayMatcher.DisplayFacts(id: 10, location: "B", productName: "X", vendorID: 1, productID: 2, serialNumber: 0),
            DDCDisplayMatcher.DisplayFacts(id: 11, location: "A", productName: "X", vendorID: 1, productID: 2, serialNumber: 0),
        ]
        let entries = DDCDisplayMatcher.assign(pairs: [(1, a), (2, b)], displays: displays)
        XCTAssertEqual(entries[0].displayID, 11)
        XCTAssertEqual(entries[1].displayID, 10)
    }
}
