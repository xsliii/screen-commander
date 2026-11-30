import CoreGraphics
import Foundation
import ScreenCommanderCore

private let ddcUsage = """
usage:
  sccli ddc list
  sccli ddc get <display> <vcp-hex> [--repeat N] [--spec-checksum]
  sccli ddc set <display> <vcp-hex> <value> [--confirm]
  sccli watch <display> [--interval seconds]
<display>: CGDirectDisplayID, dispextN / framebuffer name, EDID UUID prefix or product name substring (e.g. ZOWIE)
"""

func runDDC(_ args: [String]) -> Int32 {
    guard let sub = args.first else { return ddcFail(ddcUsage, code: 64) }
    let rest = Array(args.dropFirst())
    switch sub {
    case "list": return ddcList()
    case "get": return ddcGet(rest)
    case "set": return ddcSet(rest)
    default: return ddcFail("unknown ddc command: \(sub)\n\(ddcUsage)", code: 64)
    }
}

func runWatch(_ args: [String]) -> Int32 {
    guard let target = args.first else { return ddcFail(ddcUsage, code: 64) }
    let interval = ddcOption("--interval", in: args).flatMap(Double.init) ?? 1.0
    guard interval > 0 else { return ddcFail("invalid --interval", code: 64) }

    let service = DDCService()
    let entry: DDCServiceEntry
    do { entry = try ddcResolve(target, service: service) } catch { return ddcFail("\(error)") }

    setvbuf(stdout, nil, _IOLBF, 0)
    print("watching VCP 0x60 on \(ddcLabel(entry)) every \(interval)s (Ctrl-C to stop)")
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var previous: String?
    while true {
        let started = Date()
        let line: String
        do {
            let (current, max) = try service.read(vcp: VCPCode.inputSource.rawValue, entry: entry)
            line = String(format: "0x%04X (%@) max=0x%04X", current, InputSource.describe(current), max)
        } catch {
            line = "ERROR \(error)"
        }
        let marker = (previous != nil && previous != line) ? " *changed*" : ""
        print("\(formatter.string(from: started)) \(line)\(marker)")
        previous = line
        let remaining = interval - Date().timeIntervalSince(started)
        if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
    }
}

// MARK: Subcommands

private func ddcList() -> Int32 {
    let entries = DDCDisplayMatcher.scan()
    if entries.isEmpty {
        print("no external DDC service found")
        return 1
    }
    for e in entries {
        print(ddcLabel(e))
        print("  framebuffer: \(e.framebufferPath)")
        print("  proxy entry: " + String(format: "0x%llx", e.proxyEntryID) + " (\(e.backend.rawValue))")
        print("  edid uuid:   \(e.edidUUID ?? "-")")
        let vendor = e.vendorID.map { String(format: "0x%04X", $0) } ?? "-"
        let product = e.productID.map { String(format: "0x%04X", $0) } ?? "-"
        print("  vendor/product/serial: \(vendor) / \(product) / \(e.serialNumber.map(String.init) ?? "-") (\(e.alphanumericSerial ?? "-"))")
        if let id = e.displayID {
            print("  matched:     display \(id)\(CGDisplayIsMain(id) != 0 ? " (main)" : "") score \(e.matchScore)")
        } else {
            print("  matched:     none")
        }
    }
    return 0
}

private func ddcGet(_ args: [String]) -> Int32 {
    let positional = ddcPositional(args)
    guard positional.count >= 2, let vcp = ddcParseHex(positional[1]).flatMap({ UInt8(exactly: $0) }) else {
        return ddcFail(ddcUsage, code: 64)
    }
    let repeatCount = ddcOption("--repeat", in: args).flatMap(Int.init) ?? 1
    var options = DDCService.Options()
    if args.contains("--spec-checksum") { options.readRequestSeed = DDCPacket.requestSeed }
    let service = DDCService(options: options)
    let entry: DDCServiceEntry
    do { entry = try ddcResolve(positional[0], service: service) } catch { return ddcFail("\(error)") }

    var failures = 0
    for i in 0 ..< max(1, repeatCount) {
        let started = Date()
        do {
            let (current, max) = try service.read(vcp: vcp, entry: entry)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            var line = String(format: "%@ VCP 0x%02X current=%u (0x%04X) max=%u (0x%04X) %dms",
                              ddcLabel(entry), vcp, current, current, max, max, ms)
            if vcp == VCPCode.inputSource.rawValue { line += " input=\(InputSource.describe(current))" }
            print(repeatCount > 1 ? "[\(i + 1)] \(line)" : line)
        } catch {
            failures += 1
            print("\(repeatCount > 1 ? "[\(i + 1)] " : "")ERROR \(error)")
        }
    }
    if repeatCount > 1 { print("failures: \(failures)/\(repeatCount)") }
    return failures == 0 ? 0 : 1
}

private func ddcSet(_ args: [String]) -> Int32 {
    let positional = ddcPositional(args)
    guard positional.count >= 3,
          let vcp = ddcParseHex(positional[1]).flatMap({ UInt8(exactly: $0) }),
          let value = ddcParseNumber(positional[2]).flatMap({ UInt16(exactly: $0) }) else {
        return ddcFail(ddcUsage, code: 64)
    }
    if VCPCode(rawValue: vcp)?.isDisruptive == true, !args.contains("--confirm") {
        return ddcFail(String(format: "VCP 0x%02X can switch the display away from this Mac; pass --confirm", vcp), code: 64)
    }
    let service = DDCService()
    do {
        let entry = try ddcResolve(positional[0], service: service)
        try service.write(vcp: vcp, value: value, entry: entry)
        print(String(format: "%@ VCP 0x%02X <- %u (0x%04X)", ddcLabel(entry), vcp, value, value))
        return 0
    } catch {
        return ddcFail("\(error)")
    }
}

// MARK: Helpers

private struct DDCCLIError: Error, CustomStringConvertible {
    let description: String
}

private func ddcResolve(_ target: String, service: DDCService) throws -> DDCServiceEntry {
    let entries = service.refresh()
    if let id = UInt32(target), let hit = entries.first(where: { $0.displayID == id }) { return hit }
    if let hit = entries.first(where: { $0.framebufferName == target }) { return hit }
    let needle = target.lowercased()
    let matches = entries.filter {
        ($0.productName?.lowercased().contains(needle) ?? false)
            || ($0.edidUUID?.lowercased().hasPrefix(needle) ?? false)
    }
    if matches.count == 1 { return matches[0] }
    if matches.isEmpty { throw DDCCLIError(description: "no DDC display matches '\(target)'") }
    throw DDCCLIError(description: "'\(target)' is ambiguous: " + matches.map(ddcLabel).joined(separator: ", "))
}

private func ddcLabel(_ e: DDCServiceEntry) -> String {
    "\(e.displayName) [\(e.framebufferName)\(e.displayID.map { ", id \($0)" } ?? "")]"
}

private func ddcParseHex(_ s: String) -> UInt32? {
    let digits = s.lowercased().hasPrefix("0x") ? String(s.dropFirst(2)) : s
    return UInt32(digits, radix: 16)
}

private func ddcParseNumber(_ s: String) -> UInt32? {
    s.lowercased().hasPrefix("0x") ? UInt32(s.dropFirst(2), radix: 16) : UInt32(s)
}

private func ddcOption(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

/// Arguments that are neither flags nor flag values.
private func ddcPositional(_ args: [String]) -> [String] {
    let valued: Set<String> = ["--repeat", "--interval"]
    var out: [String] = []
    var skip = false
    for a in args {
        if skip { skip = false; continue }
        if valued.contains(a) { skip = true; continue }
        if a.hasPrefix("--") { continue }
        out.append(a)
    }
    return out
}

private func ddcFail(_ message: String, code: Int32 = 1) -> Int32 {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    return code
}
