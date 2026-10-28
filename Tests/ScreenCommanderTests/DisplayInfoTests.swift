import XCTest
import CoreGraphics
@testable import ScreenCommanderCore

final class DisplayInfoTests: XCTestCase {
    func testInitStoresValues() {
        let info = DisplayInfo(
            id: 1, uuid: "UUID-1", name: "ZOWIE XL LCD", isMain: true, isEnabled: true,
            isBuiltin: false, bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            vendor: 0x09D1, model: 0, serial: 0
        )
        XCTAssertEqual(info.id, 1)
        XCTAssertEqual(info.name, "ZOWIE XL LCD")
        XCTAssertTrue(info.isMain)
        XCTAssertEqual(info.bounds.width, 2560)
    }
}
