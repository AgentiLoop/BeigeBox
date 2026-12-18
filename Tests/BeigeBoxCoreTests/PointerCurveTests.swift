import XCTest
@testable import BeigeBoxCore

/// Mac OS X 10.4's ADB pointer acceleration as ported from IOHIDFamily-172.8, checked against
/// an independent Python port of the same code (built-in table, 400 cpi, tracking 0.3125, the
/// speed that reproduced Tiger 10.4.11's measured cursor movement within a pixel).
final class PointerCurveTests: XCTestCase {
    let curve = PointerCurve(resolution: 400, tracking: 0.3125)

    func testSegmentsMatchSetupAcceleration() {
        XCTAssertEqual(curve.segments.count, 10)
        XCTAssertEqual(curve.segments[0].devUnits, 173056)
        XCTAssertEqual(curve.segments[0].slope, 14980)
        XCTAssertEqual(curve.segments[0].intercept, 1)
        XCTAssertEqual(curve.segments[8].slope, -17771)
        XCTAssertEqual(curve.segments[9].devUnits, 0x7FFF_FFFF)
    }

    func testReportsScaleAsScaleAxesDoes() {
        for (counts, pixels) in [(1, 0.2285919189453125), (2, 0.4571533203125), (4, 1.253173828125),
                                 (8, 3.1649169921875), (16, 6.98779296875), (32, 17.6552734375),
                                 (64, 48.337890625), (127, 80.4136962890625)] {
            XCTAssertEqual(curve.pixels(dx: counts, dy: 0).x, pixels, "\(counts) counts")
            XCTAssertEqual(curve.pixels(dx: 0, dy: -counts).y, -pixels, "\(counts) counts up")
        }
        XCTAssertEqual(curve.pixels(dx: 10, dy: 5).x, 4.252166748046875)
        XCTAssertEqual(curve.pixels(dx: 10, dy: 5).y, 2.1260833740234375)
        XCTAssertEqual(curve.pixels(dx: -30, dy: 20).x, -18.99444580078125)
        XCTAssertEqual(curve.pixels(dx: -30, dy: 20).y, 12.6629638671875)
    }

    /// Host motion of n points, sent one report a poll, moves the pointer n pixels, never
    /// past the motion, and small moves go a pixel at a time.
    func testReportsReachTheWantedPixelsWithoutPassingThem() {
        for wanted in [(1.0, 0.0), (3, -2), (17, 5), (-250, 90), (600, 0)] {
            var owed = wanted, moved = (x: 0.0, y: 0.0)
            for _ in 0..<40 {
                guard let r = curve.report(toward: owed.0, owed.1, limit: 127) else { break }
                XCTAssertLessThanOrEqual(abs(moved.x + r.x), abs(wanted.0) + 1e-9)
                XCTAssertLessThanOrEqual(abs(moved.y + r.y), abs(wanted.1) + 1e-9)
                moved.x += r.x; moved.y += r.y
                owed.0 -= r.x; owed.1 -= r.y
            }
            XCTAssertEqual(moved.x, wanted.0, accuracy: 0.25, "\(wanted)")
            XCTAssertEqual(moved.y, wanted.1, accuracy: 0.25, "\(wanted)")
        }
    }
}
