import XCTest
@testable import BeigeBoxCore

/// The rule that keeps a half-finished redraw out of the live window: no picture while the
/// guest is still drawing, one as soon as it stops, and one every `longest` seconds from a
/// guest that never does. Times are host seconds, 16 ms apart, about as the live loop asks.
final class FrameHoldTests: XCTestCase {
    private let pass = 0.016

    /// A guest that is not drawing is shown at once, every time.
    func testQuietGuestIsNeverHeld() {
        var hold = FrameHold(longest: 0.1)
        for k in 0..<10 { XCTAssertTrue(hold.takes(drawing: false, now: Double(k) * pass)) }
    }

    /// A redraw shorter than the limit is shown once, finished: nothing while it is drawn,
    /// then the picture on the first pass that ends with the guest no longer drawing.
    func testShortRedrawIsShownOnceWhenItEnds() {
        var hold = FrameHold(longest: 0.1)
        var taken: [Int] = []
        for k in 0..<8 where hold.takes(drawing: k < 5, now: Double(k) * pass) { taken.append(k) }
        XCTAssertEqual(taken, [5, 6, 7])
    }

    /// A guest that goes on drawing is shown every `longest` seconds, measured from when
    /// each held picture was first asked for, and never less often.
    func testContinuousDrawingIsShownAtTheLimit() {
        var hold = FrameHold(longest: 0.1)
        var taken: [Int] = []
        for k in 0..<32 where hold.takes(drawing: true, now: Double(k) * pass) { taken.append(k) }
        // Asked for at pass 0, taken at the first pass at least 0.1 s later (pass 7, at
        // 112 ms); the next is asked for at pass 8 and taken at pass 15, and so on.
        XCTAssertEqual(taken, [7, 15, 23, 31])
    }

    /// The limit starts again with each redraw: time spent quiet between two of them does
    /// not count against the second.
    func testEachRedrawHasItsOwnLimit() {
        var hold = FrameHold(longest: 0.1)
        XCTAssertFalse(hold.takes(drawing: true, now: 0))
        XCTAssertTrue(hold.takes(drawing: false, now: pass))
        XCTAssertFalse(hold.takes(drawing: true, now: 10), "a new redraw was shown half done")
        XCTAssertFalse(hold.takes(drawing: true, now: 10.05))
        XCTAssertTrue(hold.takes(drawing: true, now: 10.2))
    }

    /// A limit of zero turns the hold off: every picture is taken as it stands.
    func testZeroLimitNeverHolds() {
        var hold = FrameHold(longest: 0)
        for k in 0..<5 { XCTAssertTrue(hold.takes(drawing: true, now: Double(k) * pass)) }
    }
}
