import XCTest
@testable import BeigeBoxCore

/// The rule that keeps a half-finished redraw out of the live window: a picture when the
/// guest has stopped writing video memory, not before, and one anyway from a guest that
/// never stops. Times are guest cycles; the guest is run a thousand at a time while it draws.
final class FrameHoldTests: XCTestCase {
    private let piece: UInt64 = 1000

    func testContinuousWritesCannotStarvePresentationSlots() {
        var presentation = FramePresentation(interval: 1)
        XCTAssertFalse(presentation.due(at: 0, wrote: true, settled: false))
        XCTAssertFalse(presentation.due(at: 0.5, wrote: true, settled: false))
        XCTAssertTrue(presentation.due(at: 1, wrote: true, settled: false))
        XCTAssertFalse(presentation.due(at: 1.1, wrote: true, settled: false))
        XCTAssertTrue(presentation.due(at: 2, wrote: true, settled: false))
        XCTAssertTrue(presentation.due(at: 3, wrote: true, settled: false))
    }

    func testSettledPictureSurvivesDrawingResumingBeforeTheSlot() {
        var presentation = FramePresentation(interval: 1)
        XCTAssertTrue(presentation.due(at: 0, wrote: false, settled: true))
        XCTAssertFalse(presentation.due(at: 0.2, wrote: true, settled: true))
        XCTAssertFalse(presentation.due(at: 0.7, wrote: true, settled: false))
        XCTAssertTrue(presentation.due(at: 1, wrote: true, settled: false))
    }

    func testPresentationDoesNotBurstToCatchUpAndResetClearsPendingWrites() {
        var presentation = FramePresentation(interval: 1)
        XCTAssertTrue(presentation.due(at: 0, wrote: true, settled: true))
        XCTAssertTrue(presentation.due(at: 9.2, wrote: true, settled: false))
        XCTAssertFalse(presentation.due(at: 9.3, wrote: true, settled: false))
        presentation.reset()
        XCTAssertFalse(presentation.due(at: 0, wrote: false, settled: false))
        XCTAssertFalse(presentation.due(at: 0.1, wrote: true, settled: false))
        XCTAssertTrue(presentation.due(at: 1.2, wrote: false, settled: false))
    }

    func testPendingPictureCanBeCapturedBeforePacingSleepEnds() throws {
        var presentation = FramePresentation(interval: 1)
        var pacing = HostClockPacing(hostTime: 0)
        XCTAssertTrue(presentation.due(at: 0, wrote: false, settled: true))
        XCTAssertFalse(presentation.due(at: 0.9, wrote: true, settled: false))
        let wait = pacing.wait(cycles: 2, rate: 1, started: 0, now: 0.9)
        let delay = try XCTUnwrap(presentation.pendingDelay(at: 0.9))
        XCTAssertEqual(delay, 0.1, accuracy: 0.000001)
        XCTAssertLessThan(delay, wait)
        XCTAssertTrue(presentation.due(at: 0.9 + delay, wrote: true, settled: false))
        XCTAssertNil(presentation.pendingDelay(at: 1))
        XCTAssertEqual(wait - delay, 1, accuracy: 0.000001)
        XCTAssertEqual(pacing.wait(cycles: 1, rate: 1, started: 2, now: 2), 1)
    }

    func testPendingDeadlineHandlesInitialHoldOverdueAndReset() throws {
        var presentation = FramePresentation(interval: 1)
        XCTAssertNil(presentation.pendingDelay(at: 0))
        XCTAssertFalse(presentation.due(at: 0.25, wrote: true, settled: false))
        XCTAssertEqual(try XCTUnwrap(presentation.pendingDelay(at: 0.5)), 0.75)
        XCTAssertEqual(presentation.pendingDelay(at: 2), 0)
        XCTAssertTrue(presentation.due(at: 2, wrote: true, settled: false))
        XCTAssertNil(presentation.pendingDelay(at: 2))
        XCTAssertFalse(presentation.due(at: 2.1, wrote: true, settled: false))
        presentation.reset()
        XCTAssertNil(presentation.pendingDelay(at: 2.1))
    }

    /// Runs the guest for `pieces` pieces, writing video memory in those `writes` selects,
    /// and returns the pieces after which a picture was taken.
    private func run(_ hold: inout FrameHold, pieces: Int, from first: Int = 0, writes: (Int) -> Bool) -> [Int] {
        var taken: [Int] = []
        for k in first..<(first + pieces) {
            let start = UInt64(k) * piece
            if hold.ran(from: start, to: start + piece, wrote: writes(k)) { taken.append(k) }
        }
        return taken
    }

    /// A guest that writes nothing is never drawing, and no picture is asked for.
    func testQuietGuestTakesNoPicture() {
        var hold = FrameHold(settled: 10_000, longest: 1_000_000, interval: 100_000)
        XCTAssertEqual(run(&hold, pieces: 50) { _ in false }, [])
        XCTAssertFalse(hold.isDrawing)
    }

    /// One picture of a redraw, taken `settled` cycles after its last write: pauses shorter
    /// than that inside the redraw do not show it half done.
    func testRedrawIsShownOnceWhenTheGuestStopsWriting() {
        var hold = FrameHold(settled: 10_000, longest: 1_000_000, interval: 100_000)
        // Writes in pieces 0...19 and, after a pause of eight pieces, 28...39.
        let taken = run(&hold, pieces: 80) { $0 < 20 || (28..<40).contains($0) }
        XCTAssertEqual(taken, [49], "the last write ends at 40,000; ten quiet pieces later is piece 49")
        XCTAssertFalse(hold.isDrawing)
    }

    /// Two redraws with a pause of `settled` between them are two pictures.
    func testRedrawsSeparatedByALongPauseAreShownSeparately() {
        var hold = FrameHold(settled: 10_000, longest: 1_000_000, interval: 100_000)
        let taken = run(&hold, pieces: 80) { $0 < 5 || (30..<35).contains($0) }
        XCTAssertEqual(taken, [14, 44])
    }

    /// A guest that never stops is shown after `longest`, and then every `interval`, each
    /// counted from the first write after the picture before.
    func testContinuousDrawingIsShownAtTheLimitAndThenAtTheInterval() {
        var hold = FrameHold(settled: 10_000, longest: 50_000, interval: 20_000)
        let taken = run(&hold, pieces: 120) { _ in true }
        XCTAssertEqual(Array(taken.prefix(4)), [49, 69, 89, 109])
    }

    /// While the first limit runs the picture is being held back; past it, it no longer is,
    /// which is how the live loop tells a redraw worth hurrying from a guest that animates.
    func testHoldingEndsWithTheFirstLimit() {
        var hold = FrameHold(settled: 10_000, longest: 50_000, interval: 20_000)
        XCTAssertFalse(hold.isHolding)
        XCTAssertEqual(run(&hold, pieces: 10) { _ in true }, [])
        XCTAssertTrue(hold.isHolding)
        XCTAssertEqual(run(&hold, pieces: 45, from: 10) { _ in true }, [49])
        XCTAssertTrue(hold.isDrawing)
        XCTAssertFalse(hold.isHolding, "a guest that draws without a pause is not hurried for ever")
        // Once it pauses, the next redraw is held for the long limit again.
        XCTAssertEqual(run(&hold, pieces: 20, from: 55) { _ in false }, [64])
        XCTAssertEqual(run(&hold, pieces: 3, from: 75) { _ in true }, [])
        XCTAssertTrue(hold.isHolding)
    }

    /// A limit of zero holds nothing: every piece the guest wrote in is shown as it stands.
    func testZeroLimitShowsEveryWrite() {
        var hold = FrameHold(settled: 10_000, longest: 0, interval: 0)
        XCTAssertEqual(run(&hold, pieces: 5) { _ in true }, [0, 1, 2, 3, 4])
    }

    /// A machine reset starts the cycle count again; the redraw it interrupted is forgotten
    /// instead of being measured against a count that went backwards.
    func testResetForgetsTheRedrawInProgress() {
        var hold = FrameHold(settled: 10_000, longest: 1_000_000, interval: 100_000)
        XCTAssertFalse(hold.ran(from: 5_000_000, to: 5_001_000, wrote: true))
        hold.reset()
        XCTAssertFalse(hold.isDrawing)
        XCTAssertEqual(run(&hold, pieces: 30) { $0 == 0 }, [10])
    }
}
