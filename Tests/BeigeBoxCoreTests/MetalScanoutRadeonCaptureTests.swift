import XCTest
import Metal
@testable import BeigeBoxCore

/// A Radeon drawing on Metal has the window's pictures copied by the GPU on its own queue,
/// after the drawing it has queued; the picture is the one drawn from the same memory, and a
/// write after the capture does not reach it.
final class MetalScanoutRadeonCaptureTests: XCTestCase {
    func testRadeonPictureIsCopiedOnTheGPUAfterItsDrawing() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let card = ATIRadeon7000(agp: true)
        guard card.enableMetalDrawing() else { throw XCTSkip("No Metal drawing") }
        var state = DisplayState()
        state.width = 64; state.height = 16; state.depth = 6; state.start = 0x1000; state.pitch = 64 * 4
        for k in 0..<(state.pitch * state.height) { card.vram[state.start + k] = UInt8(truncatingIfNeeded: k &* 7) }
        let scanout = try MetalScanout(device: device, radeon: card)
        let expected = try scanout.render(state)
        let submissions = card.gpuSubmissions
        XCTAssertTrue(scanout.capture(state))
        XCTAssertEqual(card.gpuSubmissions, submissions + 1, "the copy was not queued on the Radeon's GPU queue")
        // A CPU write to the picture waits for the copy, so it cannot reach the captured frame.
        card.syncMetal()
        for k in 0..<(state.pitch * state.height) { card.vram[state.start + k] = ~card.vram[state.start + k] }
        // The completion handler that publishes the frame may run just after the wait returns.
        var captured = try scanout.renderCaptured()
        for _ in 0..<200 where captured == nil { usleep(5000); captured = try scanout.renderCaptured() }
        let frame = try XCTUnwrap(captured, "the GPU copy never completed")
        XCTAssertEqual(frame.pixels, expected.pixels)
    }
}
