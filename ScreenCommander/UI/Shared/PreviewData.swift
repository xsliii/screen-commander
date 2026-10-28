#if DEBUG
import CoreGraphics
import Foundation
import ScreenCommanderCore

/// Mock data for SwiftUI previews (no system access).
enum PreviewData {
    static let modes: [DisplayMode] = [
        DisplayMode(modeID: 1, width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 100),
        DisplayMode(modeID: 2, width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60),
        DisplayMode(modeID: 3, width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60),
        DisplayMode(modeID: 4, width: 1280, height: 720, pixelWidth: 2560, pixelHeight: 1440, refreshRate: 60),
    ]

    static let zowie = DisplayInfo(
        id: 5, uuid: AppSettings.zowieUUID, name: "ZOWIE XL LCD", isMain: true, isEnabled: true,
        isBuiltin: false, bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440),
        vendor: 0x09D1, model: 0x7F5A, serial: 0x0000_5445, mode: modes[0]
    )

    static let dell = DisplayInfo(
        id: 3, uuid: "62725CD4-C885-4727-89C1-FA00559E54D2", name: "DELL U2719D", isMain: false, isEnabled: true,
        isBuiltin: false, bounds: CGRect(x: 2560, y: 0, width: 2560, height: 1440),
        vendor: 0x10AC, model: 0xD0B6, serial: 0x4C30_5A4B, mode: modes[1]
    )

    static let zowieOff = DisplayInfo(
        id: 5, uuid: AppSettings.zowieUUID, name: "ZOWIE XL LCD", isMain: false, isEnabled: false,
        isBuiltin: false, bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440),
        vendor: 0x09D1, model: 0x7F5A, serial: 0x0000_5445
    )

    static let zowieDDC = DDCValues(input: 0x0F, inputMax: 0x11, brightness: 70, brightnessMax: 100,
                                    volume: 30, volumeMax: 100, isSupported: true, lastUpdated: Date())
    static let dellDDC = DDCValues(input: 0x0F0F, inputMax: 0x11, brightness: 45, brightnessMax: 100,
                                   isSupported: true, lastUpdated: Date())

    static let zowieSnapshot = DisplaySnapshot(display: zowie, ddc: zowieDDC, modes: modes,
                                               inputOptions: [0x0F, 0x03, 0x11, 0x12], macInput: 0x0F, isBusy: false)
    static let dellSnapshot = DisplaySnapshot(display: dell, ddc: dellDDC, modes: modes,
                                              inputOptions: [0x0F, 0x10, 0x11, 0x12], macInput: nil, isBusy: false)
    static let zowieOffSnapshot = DisplaySnapshot(display: zowieOff, ddc: nil, modes: [],
                                                  inputOptions: [0x0F, 0x03, 0x11, 0x12], macInput: 0x0F, isBusy: false)

    static let log: [LogEntry] = [
        LogEntry(date: Date().addingTimeInterval(-120), level: .info, message: "ZOWIE XL LCD getrennt"),
        LogEntry(date: Date().addingTimeInterval(-60), level: .warning, message: "DDC 0x60: bad checksum"),
        LogEntry(date: Date(), level: .error,
                 message: "DELL U2719D konnte nicht getrennt werden: refusing to disable 3: no other display is showing this Mac"),
    ]

    static let profiles: [SwitchProfileConfig] = [
        SwitchProfileConfig(name: "PC", displayUUID: AppSettings.zowieUUID, targetInput: 0x11),
    ]
}
#endif
