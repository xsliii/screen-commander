import CoreGraphics
import XCTest
@testable import ScreenCommanderCore

private final class RecordingApplier: DisplayEnableApplying, @unchecked Sendable {
    private(set) var calls: [(Bool, CGDirectDisplayID)] = []
    func apply(enabled: Bool, for displayID: CGDirectDisplayID) throws -> CGConfigureOption {
        calls.append((enabled, displayID))
        return .permanently
    }
}

private func display(_ id: CGDirectDisplayID, enabled: Bool, main: Bool = false) -> DisplayInfo {
    DisplayInfo(id: id, uuid: "UUID-\(id)", name: "D\(id)", isMain: main, isEnabled: enabled,
                isBuiltin: false, bounds: .zero, vendor: 0, model: 0, serial: 0)
}

final class DisplayTogglerTests: XCTestCase {
    private func makeToggler(_ displays: [DisplayInfo]) -> (DisplayToggler, RecordingApplier) {
        let applier = RecordingApplier()
        return (DisplayToggler(listProvider: { displays }, applier: applier), applier)
    }

    func testRefusesToDisableOnlyDisplay() {
        let (toggler, applier) = makeToggler([display(5, enabled: true, main: true)])
        XCTAssertThrowsError(try toggler.setEnabled(false, for: 5)) {
            XCTAssertEqual($0 as? DisplayToggleError, .lastActiveDisplay(5))
        }
        XCTAssertTrue(applier.calls.isEmpty)
    }

    func testRefusesWhenOtherDisplaysAreAlreadyDisabled() {
        let (toggler, applier) = makeToggler([display(5, enabled: true, main: true), display(3, enabled: false)])
        XCTAssertThrowsError(try toggler.setEnabled(false, for: 5)) {
            XCTAssertEqual($0 as? DisplayToggleError, .lastActiveDisplay(5))
        }
        XCTAssertTrue(applier.calls.isEmpty)
    }

    func testAllowsDisableWhenAnotherDisplayStaysActive() throws {
        let (toggler, applier) = makeToggler([display(5, enabled: true, main: true), display(3, enabled: true)])
        try toggler.setEnabled(false, for: 3)
        XCTAssertEqual(applier.calls.count, 1)
        XCTAssertEqual(applier.calls.first?.0, false)
        XCTAssertEqual(applier.calls.first?.1, 3)
        XCTAssertEqual(toggler.lastOption, .permanently)
    }

    func testRefusesUnknownDisplay() {
        let (toggler, applier) = makeToggler([display(5, enabled: true), display(3, enabled: true)])
        XCTAssertThrowsError(try toggler.setEnabled(false, for: 42)) {
            XCTAssertEqual($0 as? DisplayToggleError, .displayNotFound(42))
        }
        XCTAssertTrue(applier.calls.isEmpty)
    }

    func testEnableSkipsSafetyCheck() throws {
        let (toggler, applier) = makeToggler([display(5, enabled: true)])
        try toggler.setEnabled(true, for: 3)
        XCTAssertEqual(applier.calls.count, 1)
        XCTAssertEqual(applier.calls.first?.0, true)
    }

    func testValidateDisableIsPure() {
        XCTAssertNoThrow(try DisplayToggler.validateDisable(3, in: [display(5, enabled: true), display(3, enabled: true)]))
        XCTAssertThrowsError(try DisplayToggler.validateDisable(3, in: [display(3, enabled: true)]))
        XCTAssertThrowsError(try DisplayToggler.validateDisable(3, in: []))
    }
}
