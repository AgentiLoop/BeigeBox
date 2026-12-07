import XCTest
@testable import BeigeBoxCore

final class EthernetLinkStatusTests: XCTestCase {
    func testTransceiverLinkStatusIsActiveLow() {
        let controller = BMAC()
        XCTAssertEqual(controller.read(offset: 0x160, width: 2), 0x0001)
        controller.link = LoopbackEthernetLink()
        XCTAssertEqual(controller.read(offset: 0x160, width: 2), 0)
        controller.write(offset: 0x160, width: 2, value: 0x0301)
        XCTAssertEqual(controller.read(offset: 0x160, width: 2), 0x0300)
        controller.link = nil
        XCTAssertEqual(controller.read(offset: 0x160, width: 2), 0x0301)
        controller.reset()
        XCTAssertEqual(controller.read(offset: 0x160, width: 4), 0x00010000)
    }
}
