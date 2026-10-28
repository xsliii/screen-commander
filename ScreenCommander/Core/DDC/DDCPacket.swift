import Foundation

/// Pure DDC/CI packet building and parsing (no I/O).
///
/// Bus layout: the host writes to chip 0x37 (0x6E on the wire) with sub-address 0x51
/// (source = host), followed by the payload built here. Replies come from 0x6F with
/// source byte 0x6E as first byte, checksummed against the virtual host address 0x50.
public enum DDCPacket {
    public static let chipAddress: UInt8 = 0x37
    public static let hostAddress: UInt8 = 0x51
    public static let destinationAddress: UInt8 = 0x6E
    public static let replySeed: UInt8 = 0x50
    public static let replyLength = 11

    static let opGetVCP: UInt8 = 0x01
    static let opGetVCPReply: UInt8 = 0x02
    static let opSetVCP: UInt8 = 0x03

    /// XOR checksum over `bytes`, starting from `seed`.
    public static func checksum(seed: UInt8, _ bytes: some Sequence<UInt8>) -> UInt8 {
        bytes.reduce(seed, ^)
    }

    /// Checksum seed for host -> display payloads (0x6E ^ 0x51, per DDC/CI).
    public static let requestSeed: UInt8 = destinationAddress ^ hostAddress

    /// "Get VCP Feature" request: [0x82, 0x01, vcp, chk].
    /// - Parameter seed: MonitorControl/m1ddc use 0x6E for reads; spec says 0x6E ^ 0x51.
    public static func getVCPRequest(vcp: UInt8, seed: UInt8 = destinationAddress) -> [UInt8] {
        let body: [UInt8] = [0x80 | 2, opGetVCP, vcp]
        return body + [checksum(seed: seed, body)]
    }

    /// "Set VCP Feature" request: [0x84, 0x03, vcp, hi, lo, chk].
    public static func setVCPRequest(vcp: UInt8, value: UInt16, seed: UInt8 = requestSeed) -> [UInt8] {
        let body: [UInt8] = [0x80 | 4, opSetVCP, vcp, UInt8(value >> 8), UInt8(value & 0xFF)]
        return body + [checksum(seed: seed, body)]
    }

    public struct VCPReply: Sendable, Equatable {
        public let vcp: UInt8
        public let type: UInt8
        public let current: UInt16
        public let max: UInt16
    }

    public enum ParseError: Error, Sendable, Equatable, CustomStringConvertible {
        case tooShort(Int)
        case allZero
        case badChecksum(expected: UInt8, actual: UInt8)
        case badOpcode(UInt8)
        case unsupportedVCP(UInt8)
        case vcpMismatch(expected: UInt8, actual: UInt8)

        public var description: String {
            switch self {
            case .tooShort(let n): "reply too short (\(n) bytes)"
            case .allZero: "empty reply (all zero)"
            case .badChecksum(let e, let a): String(format: "bad checksum (expected 0x%02X, got 0x%02X)", e, a)
            case .badOpcode(let op): String(format: "unexpected opcode 0x%02X", op)
            case .unsupportedVCP(let v): String(format: "VCP 0x%02X unsupported by display", v)
            case .vcpMismatch(let e, let a): String(format: "reply for VCP 0x%02X, expected 0x%02X", a, e)
            }
        }
    }

    /// Parses an 11 byte "Get VCP Feature Reply":
    /// [0x6E, 0x88, 0x02, result, vcp, type, maxHi, maxLo, curHi, curLo, chk].
    public static func parseVCPReply(_ bytes: [UInt8], expectedVCP: UInt8) throws(ParseError) -> VCPReply {
        guard bytes.count >= replyLength else { throw .tooShort(bytes.count) }
        let reply = Array(bytes.prefix(replyLength))
        guard reply.contains(where: { $0 != 0 }) else { throw .allZero }
        let expected = checksum(seed: replySeed, reply[0 ..< replyLength - 1])
        guard expected == reply[replyLength - 1] else {
            throw .badChecksum(expected: expected, actual: reply[replyLength - 1])
        }
        guard reply[2] == opGetVCPReply else { throw .badOpcode(reply[2]) }
        guard reply[3] == 0 else { throw .unsupportedVCP(reply[4]) }
        guard reply[4] == expectedVCP else { throw .vcpMismatch(expected: expectedVCP, actual: reply[4]) }
        return VCPReply(
            vcp: reply[4],
            type: reply[5],
            current: UInt16(reply[8]) << 8 | UInt16(reply[9]),
            max: UInt16(reply[6]) << 8 | UInt16(reply[7])
        )
    }
}
