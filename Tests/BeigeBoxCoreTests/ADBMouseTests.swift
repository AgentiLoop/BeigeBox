import XCTest
@testable import BeigeBoxCore

/// The ADB mouse's two protocols. Rhapsody DR2 and Mac OS X Server 1.2 ask it for the
/// extended one (handler 4), read its description from register 1, and take the right
/// button to be down only when a mouse with more than one button reports its second,
/// third and fourth all down (their kernels' `mouseInit`, `mouse_adbhandler` and
/// `dispatchPointerEvent:`, read on 2026-12-12).
final class ADBMouseTests: XCTestCase {
    private let talk3: UInt8 = 0x3F, listen3: UInt8 = 0x3B, talk1: UInt8 = 0x3D

    func testClassicProtocolReportsOneButton() {
        var bus = ADBBus()
        XCTAssertEqual(bus.command(talk3, []).0, [0x63, 1])
        XCTAssertEqual(bus.mouseReport(dx: 0, dy: 0, buttons: 0), [0x80, 0x80])
        XCTAssertEqual(bus.mouseReport(dx: 3, dy: -2, buttons: 1), [0x7E, 0x83])
        XCTAssertEqual(bus.mouseReport(dx: 0, dy: 0, buttons: 2), [0x80, 0x80], "no second button in this protocol")
        XCTAssertTrue(bus.command(talk1, []).1, "a classic mouse has no register 1")
        _ = bus.command(listen3, [0x03, 2])
        XCTAssertEqual(bus.command(talk3, []).0, [0x63, 2])
        XCTAssertEqual(bus.mouseReport(dx: 0, dy: 0, buttons: 3), [0x00, 0x80])
    }

    func testExtendedProtocolIsAcceptedAndDescribesATwoButtonMouse() {
        var bus = ADBBus()
        _ = bus.command(listen3, [0x03, 4])
        XCTAssertEqual(bus.command(talk3, []).0, [0x63, 4])
        let (description, timedOut) = bus.command(talk1, [])
        XCTAssertFalse(timedOut)
        XCTAssertEqual(description.count, 8)
        XCTAssertEqual(Array(description[4...]), [0x00, 0xC8, 1, 2], "200 counts to the inch, a mouse, two buttons")
        _ = bus.command(listen3, [0x03, 3])
        XCTAssertEqual(bus.command(talk3, []).0, [0x63, 4], "handlers it does not have are refused")
        XCTAssertTrue(bus.command(0x2D, []).1, "the keyboard has no such register")
    }

    func testExtendedProtocolReportsTheSecondButtonInEveryOtherButtonsBit() {
        var bus = ADBBus()
        _ = bus.command(listen3, [0x03, 4])
        XCTAssertEqual(bus.mouseReport(dx: 0, dy: 0, buttons: 0), [0x80, 0x80, 0x88])
        XCTAssertEqual(bus.mouseReport(dx: 0, dy: 0, buttons: 1), [0x00, 0x80, 0x88])
        XCTAssertEqual(bus.mouseReport(dx: 0, dy: 0, buttons: 2), [0x80, 0x00, 0x00])
        XCTAssertEqual(bus.mouseReport(dx: 0, dy: 0, buttons: 3), [0x00, 0x00, 0x00])
        // Ten-bit two's complement movement: the third byte carries bits 9-7 of each axis.
        XCTAssertEqual(bus.mouseReport(dx: 5, dy: 63, buttons: 0), [0xBF, 0x85, 0x88])
        XCTAssertEqual(bus.mouseReport(dx: -1, dy: -63, buttons: 0), [0xC1, 0xFF, 0xFF])
    }
}
