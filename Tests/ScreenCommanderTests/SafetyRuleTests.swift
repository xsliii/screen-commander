import CoreGraphics
import XCTest
@testable import ScreenCommanderCore

private struct FixedVisibility: DisplayVisibilityChecking {
    let hidden: Set<CGDirectDisplayID>
    func isShowingMac(_ display: DisplayInfo) -> Bool { !hidden.contains(display.id) }
}

final class SafetyRuleTests: XCTestCase {
    private let displays = [makeDisplay(5, uuid: "Z", main: true), makeDisplay(3, uuid: "D", origin: CGPoint(x: 2560, y: 0))]

    func testRefusesWhenRemainingDisplayShowsOtherInput() {
        XCTAssertThrowsError(try DisplayToggler.validateDisable(3, in: displays, visibility: FixedVisibility(hidden: [5]))) {
            XCTAssertEqual($0 as? DisplayToggleError, .noVisibleDisplayRemaining(3))
        }
    }

    func testAllowsWhenRemainingDisplayVisible() {
        XCTAssertNoThrow(try DisplayToggler.validateDisable(3, in: displays, visibility: FixedVisibility(hidden: [3])))
    }

    func testLastActiveRuleStillWins() {
        XCTAssertThrowsError(try DisplayToggler.validateDisable(5, in: [displays[0]], visibility: FixedVisibility(hidden: []))) {
            XCTAssertEqual($0 as? DisplayToggleError, .lastActiveDisplay(5))
        }
    }

    func testTogglerUsesInjectedVisibility() {
        let world = FakeWorld(displays)
        let toggler = DisplayToggler(listProvider: { world.liveDisplays() }, applier: world,
                                     visibility: FixedVisibility(hidden: [5]))
        XCTAssertThrowsError(try toggler.setEnabled(false, for: 3))
        XCTAssertTrue(world.enableCalls.isEmpty)
    }

    func testDDCCheckerComparesMacInput() {
        let ddc = FakeDDC()
        ddc.values[5] = [0x60: 0x11]  // ZOWIE on HDMI1 (PC)
        let checker = DDCInputVisibilityChecker(ddc: ddc) { $0 == "Z" ? 0x0F : nil }
        XCTAssertFalse(checker.isShowingMac(displays[0]))
        ddc.values[5] = [0x60: 0x0F]
        XCTAssertTrue(checker.isShowingMac(displays[0]))
        ddc.values[5] = [0x60: 0x010F]  // high byte ignored
        XCTAssertTrue(checker.isShowingMac(displays[0]))
    }

    func testDDCCheckerAssumesVisibleWhenUnknown() {
        let ddc = FakeDDC()
        ddc.failingDisplays = [5]
        let checker = DDCInputVisibilityChecker(ddc: ddc) { $0 == "Z" ? 0x0F : nil }
        XCTAssertTrue(checker.isShowingMac(displays[0]), "DDC failure = not checkable = visible")
        let readsBefore = ddc.reads
        XCTAssertTrue(checker.isShowingMac(displays[1]), "no Mac input configured = visible")
        XCTAssertEqual(ddc.reads, readsBefore + 1, "only the power read without configured Mac input")
    }

    func testDDCCheckerTreatsPoweredOffAsHidden() {
        let ddc = FakeDDC()
        ddc.values[5] = [0x60: 0x0F, 0xD6: 5]  // XL2750 after power button: input still reads DP
        ddc.values[3] = [0xD6: 4]
        let checker = DDCInputVisibilityChecker(ddc: ddc) { $0 == "Z" ? 0x0F : nil }
        XCTAssertFalse(checker.isShowingMac(displays[0]))
        XCTAssertFalse(checker.isShowingMac(displays[1]), "power off counts even without Mac input")
        ddc.values[5]?[0xD6] = 1
        XCTAssertTrue(checker.isShowingMac(displays[0]))
    }

    func testDisconnectDellRefusedWhileZowieOnPC() {
        let ddc = FakeDDC()
        ddc.values[5] = [0x60: 0x11]
        let world = FakeWorld(displays)
        let checker = DDCInputVisibilityChecker(ddc: ddc) { $0 == "Z" ? 0x0F : nil }
        let toggler = DisplayToggler(listProvider: { world.liveDisplays() }, applier: world, visibility: checker)
        XCTAssertThrowsError(try toggler.setEnabled(false, for: 3)) {
            XCTAssertEqual($0 as? DisplayToggleError, .noVisibleDisplayRemaining(3))
        }
        ddc.values[5] = [0x60: 0x0F]
        XCTAssertNoThrow(try toggler.setEnabled(false, for: 3))
    }
}
