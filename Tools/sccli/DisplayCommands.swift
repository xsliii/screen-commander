import CoreGraphics
import Foundation
import ScreenCommanderCore

private let registry = DisplayRegistry()
private let ddcService = DDCService()
private let controller = DisplayController(settings: AppSettingsStore(), ddc: ddcService, registry: registry)

func runList(_ args: [String]) -> Int32 {
    printTable(blocking { await controller.displays() })
    return 0
}

func runDisable(_ args: [String]) -> Int32 {
    guard let query = args.first else { return usageError("disable <id|uuid|name-substring>") }
    guard let display = resolveDisplay(query) else { return 1 }
    do {
        let record = try blockingThrows { try await controller.disconnect(uuid: display.uuid) }
        log("disable \(display.id) ok (symbol: \(symbolName())), persisted \(record.uuid)")
        return 0
    } catch {
        log("disable \(display.id) failed: \(error)")
        return 1
    }
}

func runEnable(_ args: [String]) -> Int32 {
    let usage = "enable <id|uuid|name-substring> [--no-input]"
    guard let query = positionalArgs(args, valued: []).first else { return usageError(usage) }
    guard let display = resolveDisplay(query) else { return 1 }
    let switchInput = !args.contains("--no-input")
    do {
        let report = try blockingThrows { try await controller.connect(uuid: display.uuid, switchToMacInput: switchInput) }
        printReport(report)
        return 0
    } catch {
        log("enable \(display.uuid) failed: \(error)")
        return 1
    }
}

func runReconnectAll(_ args: [String]) -> Int32 {
    let results = blocking { await controller.reconnectAll(switchToMacInput: !args.contains("--no-input")) }
    if results.isEmpty { log("no disconnected displays persisted") }
    var status: Int32 = 0
    for (uuid, result) in results {
        switch result {
        case .success(let report): printReport(report)
        case .failure(let error):
            log("enable \(uuid) failed: \(error)")
            status = 1
        }
    }
    return status
}

func runModes(_ args: [String]) -> Int32 {
    guard let query = args.first else { return usageError("modes <id|uuid|name>") }
    guard let display = resolveDisplay(query) else { return 1 }
    let current = DisplayModes.current(for: display.id)
    for m in DisplayModes.available(for: display.id) {
        print("\(m.modeID == current?.modeID ? "*" : " ") \(String(m.modeID).padding(toLength: 6, withPad: " ", startingAt: 0)) \(m.label)  [\(m.pixelWidth)x\(m.pixelHeight) px]")
    }
    return 0
}

func runSetMode(_ args: [String]) -> Int32 {
    guard args.count >= 2, let modeID = Int32(args[1]) else { return usageError("set-mode <id|uuid|name> <mode-id>") }
    guard let display = resolveDisplay(args[0]) else { return 1 }
    guard let mode = DisplayModes.available(for: display.id).first(where: { $0.modeID == modeID }) else {
        log("mode \(modeID) not available for \(display.name)")
        return 1
    }
    do {
        try blockingThrows { try await controller.setMode(mode, uuid: display.uuid) }
        log("mode set: \(mode.label)")
        return 0
    } catch {
        log("set-mode failed: \(error)")
        return 1
    }
}

func runToggleTest(_ args: [String]) -> Int32 {
    let usage = "toggle-test <id|uuid|name> [--seconds N] [--ddc-probe]"
    guard let query = positionalArgs(args, valued: ["--seconds"]).first else { return usageError(usage) }
    var seconds = 4.0
    if let idx = args.firstIndex(of: "--seconds") {
        guard idx + 1 < args.count, let value = Double(args[idx + 1]), value > 0, value <= 60 else {
            return usageError("--seconds expects a number in (0, 60]")
        }
        seconds = value
    }
    let probeDDC = args.contains("--ddc-probe")
    guard let target = resolveDisplay(query) else { return 1 }
    let id = target.id

    print("== before")
    let before = registry.listDisplays()
    printTable(before)
    printLists()

    var ddcEntry: DDCServiceEntry?
    if probeDDC {
        ddcEntry = ddcService.refresh().first { $0.displayID == id }
        if let e = ddcEntry {
            log("ddc entry: \(e.displayName) [\(e.framebufferName)] proxy \(String(format: "0x%llx", e.proxyEntryID))")
            probe(ddcService, e, label: "before")
        } else {
            log("ddc entry: none matched display \(id); probing disabled")
        }
    }

    let observer = DisplayReconfigurationObserver { changed, flags in
        log("reconfig id=\(changed) flags=\(flags.debugNames)")
    }
    defer { observer.invalidate() }

    let guardian = ReEnableGuard(uuid: target.uuid)
    guardian.install()
    defer { guardian.restoreIfNeeded(reason: "defer") }

    print("== disable \(id)")
    do {
        let record = try blockingThrows { try await controller.disconnect(uuid: target.uuid) }
        guardian.armed = true
        log("disable ok (symbol: \(symbolName())), snapshot main \(record.arrangement.mainUUID ?? "-")")
    } catch {
        log("disable failed: \(error)")
        return 1
    }

    spin(seconds: min(1.0, seconds))
    print("== during (after \(min(1.0, seconds))s)")
    printTable(blocking { await controller.displays() })
    printLists()
    if let e = ddcEntry {
        let present = DDCDisplayMatcher.scan().contains { $0.proxyEntryID == e.proxyEntryID }
        log("ddc proxy \(String(format: "0x%llx", e.proxyEntryID)) still in registry: \(present)")
        let end = Date().addingTimeInterval(max(0, seconds - 1.0))
        while Date() < end {
            let started = Date()
            probe(ddcService, e, label: "disconnected")
            spin(seconds: min(max(0, 1.0 - Date().timeIntervalSince(started)), end.timeIntervalSinceNow))
        }
    } else {
        spin(seconds: max(0, seconds - 1.0))
    }

    print("== enable \(id)")
    var status: Int32 = 0
    do {
        // Read-only regarding DDC: never switch inputs from a test.
        let report = try blockingThrows { try await controller.connect(uuid: target.uuid, switchToMacInput: false) }
        guardian.armed = false
        printReport(report)
    } catch {
        log("enable failed: \(error)")
        status = 1
    }

    print("== after")
    let after = registry.listDisplays()
    printTable(after)
    printLists()
    if let e = ddcEntry { probe(ddcService, e, label: "after") }
    if let back = after.first(where: { $0.uuid == target.uuid }) {
        log("returned: id \(target.id)->\(back.id), bounds \(fmt(target.bounds))->\(fmt(back.bounds)), enabled=\(back.isEnabled), main=\(back.isMain)")
        if !back.isEnabled { status = 1 }
        if back.bounds.origin != target.bounds.origin { log("WARNING: origin differs from before") }
    } else {
        log("WARNING: display \(target.uuid) did not come back")
        status = 1
    }
    let leftover = AppSettingsStore().load().disconnectedDisplays[target.uuid] != nil
    if leftover {
        log("WARNING: persisted record still present")
        status = 1
    }
    return status
}

func notImplemented(_ name: String) -> Int32 {
    FileHandle.standardError.write(Data("\(name): not implemented\n".utf8))
    return 1
}

private final class ReEnableGuard: @unchecked Sendable {
    let uuid: String
    var armed = false
    private var sources: [DispatchSourceSignal] = []

    init(uuid: String) { self.uuid = uuid }

    func install() {
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [self] in
                restoreIfNeeded(reason: "signal \(sig)")
                exit(128 + sig)
            }
            source.resume()
            sources.append(source)
        }
    }

    func restoreIfNeeded(reason: String) {
        guard armed else { return }
        armed = false
        let uuid = uuid
        do {
            let report = try blockingThrows { try await controller.connect(uuid: uuid, switchToMacInput: false) }
            log("re-enabled \(uuid) (\(reason)): \(report.arrangement)")
        } catch {
            log("ERROR re-enabling \(uuid) (\(reason)): \(error)")
        }
    }
}

private func printReport(_ r: ConnectReport) {
    if r.alreadyConnected {
        log("\(r.uuid) already connected (id \(r.displayID)), persistence cleared")
        return
    }
    log("enable \(r.displayID) ok, input switched: \(r.inputSwitched), \(r.arrangement), main now \(CGMainDisplayID())")
    for w in r.warnings { log("warning: \(w)") }
}

/// Runs async work while pumping the main run loop (reconfiguration callbacks, signal sources).
private func blockingThrows<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let box = BlockingBox<T>()
    Task {
        do { box.set(.success(try await body())) } catch { box.set(.failure(error)) }
    }
    while box.get() == nil {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    return try box.get()!.get()
}

private func blocking<T: Sendable>(_ body: @escaping @Sendable () async -> T) -> T {
    try! blockingThrows { await body() }
}

private final class BlockingBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<T, Error>?
    func set(_ v: Result<T, Error>) { lock.withLock { value = v } }
    func get() -> Result<T, Error>? { lock.withLock { value } }
}

private func probe(_ ddc: DDCService, _ entry: DDCServiceEntry, label: String) {
    let started = Date()
    do {
        let (current, max) = try ddc.read(vcp: VCPCode.inputSource.rawValue, entry: entry)
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        log(String(format: "ddc %@: 0x60 = 0x%04X (%@) max=0x%04X %dms", label, current, InputSource.describe(current), max, ms))
    } catch {
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        log("ddc \(label): ERROR \(error) \(ms)ms")
    }
}

/// Arguments that are neither flags nor values of `valued` flags.
private func positionalArgs(_ args: [String], valued: Set<String>) -> [String] {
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

/// Runs the main run loop so reconfiguration callbacks and signal sources fire.
private func spin(seconds: Double) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        RunLoop.main.run(mode: .default, before: min(end, Date().addingTimeInterval(0.1)))
    }
}

private func resolveDisplay(_ query: String) -> DisplayInfo? {
    let displays = blocking { await controller.displays() }
    if let id = UInt32(query) {
        if let hit = displays.first(where: { $0.id == id }) { return hit }
        log("no display with id \(id)")
        return nil
    }
    if query.count == 36, query.contains("-") {
        if let match = displays.first(where: { $0.uuid.caseInsensitiveCompare(query) == .orderedSame }) { return match }
        if let id = DisplayRegistry.displayID(forUUID: query) { return registry.info(for: id, isEnabled: false) }
    }
    let matches = displays.filter { $0.name.localizedCaseInsensitiveContains(query) }
    switch matches.count {
    case 1: return matches[0]
    case 0: log("no display matches '\(query)'")
    default: log("'\(query)' is ambiguous: \(matches.map { "\($0.id) \($0.name)" }.joined(separator: ", "))")
    }
    return nil
}

private func printTable(_ displays: [DisplayInfo]) {
    let header = ["id", "uuid", "name", "main", "enabled", "bounds", "mode"]
    let rows = displays.map {
        ["\($0.id)", $0.uuid, $0.name, $0.isMain ? "yes" : "no", $0.isEnabled ? "yes" : "no", fmt($0.bounds),
         $0.mode?.label ?? "-"]
    }
    let widths = header.indices.map { col in ([header] + rows).map { $0[col].count }.max() ?? 0 }
    for row in [header] + rows {
        print(row.enumerated().map { $1.padding(toLength: widths[$0], withPad: " ", startingAt: 0) }
            .joined(separator: "  "))
    }
}

private func printLists() {
    print("online: \(DisplayRegistry.onlineDisplayIDs())  active: \(DisplayRegistry.activeDisplayIDs())  main: \(CGMainDisplayID())")
}

private func fmt(_ r: CGRect) -> String {
    "\(Int(r.origin.x)),\(Int(r.origin.y)) \(Int(r.width))x\(Int(r.height))"
}

private func symbolName() -> String {
    (try? SkyLightBridge.shared.get().symbolName) ?? "-"
}

private func log(_ message: String) {
    print("[\(String(format: "%.3f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000)))] \(message)")
}

private func usageError(_ usage: String) -> Int32 {
    FileHandle.standardError.write(Data("usage: sccli \(usage)\n".utf8))
    return 64
}
