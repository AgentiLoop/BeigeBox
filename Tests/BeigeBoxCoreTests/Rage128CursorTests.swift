import XCTest
import Metal
@testable import BeigeBoxCore

final class Rage128CursorTests: XCTestCase {
    private let mmio: UInt32 = 0x9400_0000
    private let io: UInt32 = 0x1000
    private let image = 0x0100_0000

    private func configured() throws -> ATIRage128Pro {
        let card = ATIRage128Pro()
        try card.write(offset: 0x18, width: 4, value: mmio.byteSwapped)
        try card.write(offset: 0x14, width: 4, value: io.byteSwapped)
        try card.write(offset: 4, width: 1, value: 3)
        try card.setFirmwareMode(width: 64, height: 72, depth: 32)
        return card
    }

    private func set(_ card: ATIRage128Pro, _ offset: UInt32, _ value: UInt32) throws {
        try card.memoryWrite(mmio + offset, width: 4, value: value.byteSwapped)
    }

    private func get(_ card: ATIRage128Pro, _ offset: UInt32) throws -> UInt32 {
        try card.memoryRead(mmio + offset, width: 4).byteSwapped
    }

    private func position(_ card: ATIRage128Pro, left: Int, top: Int, x: Int, y: Int) throws {
        try set(card, 0x268, 0x8000_0000 | UInt32(x) << 16 | UInt32(y))
        try set(card, 0x264, 0x8000_0000 | UInt32(left) << 16 | UInt32(top))
        try set(card, 0x260, UInt32(image + y * 16))
    }

    func testEnableColorsGeometryAndReservedMasks() throws {
        let card = try configured()
        XCTAssertFalse(try XCTUnwrap(card.displayState()).cursorVisible)
        try position(card, left: 12, top: 9, x: 7, y: 3)
        try set(card, 0x26C, 0xAB12_3456)
        try set(card, 0x270, 0xCD98_7654)
        try set(card, 0x50, 0x0301_0600)
        let state = try XCTUnwrap(card.displayState())
        XCTAssertTrue(state.cursorVisible)
        XCTAssertTrue(state.cursorPlanar)
        XCTAssertEqual([state.cursorBase, state.cursorLeft, state.cursorTop, state.cursorSkipX, state.cursorSkipY],
                       [image + 48, 12, 9, 7, 3])
        XCTAssertEqual(state.cursorColor0, 0x1234_5600)
        XCTAssertEqual(state.cursorColor1, 0x9876_5400)
        XCTAssertEqual(try get(card, 0x26C), 0x0012_3456)
        XCTAssertEqual(try get(card, 0x270), 0x0098_7654)
        for (offset, mask): (UInt32, UInt32) in [(0x260, 0x81FF_FFF0), (0x264, 0x87FF_07FF), (0x268, 0x803F_003F)] {
            try set(card, offset, .max)
            XCTAssertEqual(try get(card, offset), mask)
        }
        XCTAssertEqual(try XCTUnwrap(card.displayState()).cursorBase, image + 48, "locked geometry must not reach scanout")
        try set(card, 0x50, 0x0300_0600)
        XCTAssertFalse(try XCTUnwrap(card.displayState()).cursorVisible)
    }

    func testSharedLockHoldsGeometryUntilAnyRegisterUnlocks() throws {
        let card = try configured()
        try position(card, left: 2, top: 4, x: 0, y: 0)
        let original = try XCTUnwrap(card.displayState())
        for unlock: UInt32 in [0x260, 0x264, 0x268] {
            try set(card, 0x268, 0x8005_0007)
            try set(card, 0x264, 0x800B_000D)
            try set(card, 0x260, 0x8100_0070)
            for offset: UInt32 in [0x260, 0x264, 0x268] {
                XCTAssertNotEqual(try get(card, offset) & 0x8000_0000, 0)
            }
            XCTAssertEqual(card.displayState(), original)
            let pending = try get(card, unlock)
            try set(card, unlock, pending & 0x7FFF_FFFF)
            let active = try XCTUnwrap(card.displayState())
            XCTAssertEqual([active.cursorBase, active.cursorLeft, active.cursorTop, active.cursorSkipX, active.cursorSkipY],
                           [image + 112, 11, 13, 5, 7])
            for offset: UInt32 in [0x260, 0x264, 0x268] {
                XCTAssertEqual(try get(card, offset) & 0x8000_0000, 0)
            }
            try position(card, left: 2, top: 4, x: 0, y: 0)
        }
    }

    func testByteHalfwordMirrorAndIndirectIOLanesSharePendingState() throws {
        let card = try configured()
        try set(card, 0x2264, 0x8012_0034)
        try card.memoryWrite(mmio + 0x2264, width: 2, value: 0x6705)
        XCTAssertEqual(try get(card, 0x264), 0x8012_0567)
        XCTAssertEqual(try XCTUnwrap(card.displayState()).cursorTop, 0)
        // Select the geometry register through MM_INDEX, then change a low byte via I/O MM_DATA.
        try card.ioWrite(io, width: 4, value: UInt32(0x264).byteSwapped)
        try card.ioWrite(io + 4, width: 1, value: 0x89)
        XCTAssertEqual(try card.ioRead(io + 4, width: 2), 0x8905)
        XCTAssertEqual(try get(card, 0x2264), 0x8012_0589)
        // Clearing the high lane unlocks the shared group without changing its X/Y fields.
        try card.ioWrite(io + 7, width: 1, value: 0)
        let active = try XCTUnwrap(card.displayState())
        XCTAssertEqual(active.cursorLeft, 0x12)
        XCTAssertEqual(active.cursorTop, 0x589)
        try card.memoryWrite(mmio + 0x226C, width: 2, value: 0x5634)
        try card.memoryWrite(mmio + 0x26E, width: 1, value: 0x12)
        try card.memoryWrite(mmio + 0x26F, width: 1, value: 0xFF)
        XCTAssertEqual(try get(card, 0x26C), 0x123456)
        XCTAssertEqual(try XCTUnwrap(card.displayState()).cursorColor0, 0x12345600)
        XCTAssertThrowsError(try card.memoryWrite(mmio + 0x267, width: 2, value: .max))
        XCTAssertEqual(card.displayState()?.cursorTop, 0x589)
    }

    func testColorsAndEnableAreIndependentOfGeometryLock() throws {
        let card = try configured()
        try set(card, 0x264, 0x8002_0003)
        try set(card, 0x26C, 0x123456)
        try set(card, 0x50, 0x0301_0600)
        let locked = try XCTUnwrap(card.displayState())
        XCTAssertTrue(locked.cursorVisible)
        XCTAssertEqual(locked.cursorColor0, 0x12345600)
        XCTAssertEqual(locked.cursorLeft, 0)
        XCTAssertEqual(locked.cursorTop, 0)
        try set(card, 0x260, UInt32(image))
        XCTAssertEqual(card.displayState()?.cursorLeft, 2)
        XCTAssertEqual(card.displayState()?.cursorTop, 3)
        XCTAssertEqual(locked.cursorLeft, 0, "published values must be immutable")
    }

    func testVRAMBoundsDependOnVisibleCursorHeightAndEnable() throws {
        let card = try configured()
        try set(card, 0x50, 0x0301_0600)
        try set(card, 0x260, UInt32(ATIRage128Pro.vramSize - 1024))
        XCTAssertNotNil(card.displayState())
        try set(card, 0x260, UInt32(ATIRage128Pro.vramSize - 1008))
        XCTAssertNil(card.displayState())
        try set(card, 0x268, 1)
        XCTAssertNotNil(card.displayState())
        try set(card, 0x260, UInt32(ATIRage128Pro.vramSize - 16))
        XCTAssertNil(card.displayState())
        try set(card, 0x268, 63 << 16 | 63)
        XCTAssertNotNil(card.displayState())
        try set(card, 0x268, 0)
        try set(card, 0x50, 0x0300_0600)
        XCTAssertNotNil(card.displayState(), "disabled cursor must not suppress framebuffer scanout")
    }

    func testResetClearsActivePendingColorsAndLockButPreservesImage() throws {
        let card = try configured()
        try position(card, left: 4, top: 5, x: 6, y: 7)
        try set(card, 0x26C, .max)
        try set(card, 0x270, .max)
        try set(card, 0x264, 0x8001_0002)
        card.vram[image] = 0xC5
        card.reset()
        XCTAssertNil(card.displayState())
        try card.write(offset: 0x18, width: 4, value: mmio.byteSwapped)
        try card.write(offset: 4, width: 1, value: 2)
        for offset: UInt32 in [0x260, 0x264, 0x268, 0x26C, 0x270] {
            XCTAssertEqual(try get(card, offset), 0)
        }
        try card.setFirmwareMode(width: 64, height: 72, depth: 32)
        let state = try XCTUnwrap(card.displayState())
        XCTAssertFalse(state.cursorVisible)
        XCTAssertEqual([state.cursorBase, state.cursorLeft, state.cursorTop, state.cursorSkipX, state.cursorSkipY], [0, 0, 0, 0, 0])
        XCTAssertEqual(card.vram[image], 0xC5)
    }

    private func renderer(_ card: ATIRage128Pro) throws -> MetalScanout {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device on this host") }
        return try MetalScanout(device: device, vram: card.vram, size: ATIRage128Pro.vramSize)
    }

    func testPlanarPixelsClippingAndColorsAtEveryFramebufferDepth() throws {
        let card = try configured(), renderer = try renderer(card)
        // Each row contains eight AND bytes followed by eight XOR bytes, MSB first.
        for y in 0..<64 { for x in 0..<64 {
            let code = (x / 7 + y * 3) % 4
            let bit = UInt8(1 << (7 - (x & 7)))
            if code & 2 != 0 { card.vram[image + y * 16 + x / 8] |= bit }
            if code & 1 != 0 { card.vram[image + y * 16 + 8 + x / 8] |= bit }
        } }
        try set(card, 0x26C, 0x123456)
        try set(card, 0x270, 0xABCDEF)
        for depth in [8, 15, 16, 24, 32] {
            try card.setFirmwareMode(width: 64, height: 72, depth: depth)
            let off = try XCTUnwrap(card.displayState())
            for k in 0..<(off.pitch * off.height) { card.vram[k] = UInt8(truncatingIfNeeded: k * 37 + k / 11) }
            let background = try renderer.render(off).pixels
            try set(card, 0x50, 0x0301_0000 | UInt32(off.depth) << 8)
            for (left, top, skipX, skipY) in [(0, 0, 0, 0), (10, 4, 7, 3), (0, 0, 63, 63), (63, 71, 0, 0), (100, 100, 0, 0)] {
                try position(card, left: left, top: top, x: skipX, y: skipY)
                let state = try XCTUnwrap(card.displayState())
                var expected = background
                for y in min(top, 72)..<min(72, top + 64 - skipY) { for x in min(left, 64)..<min(64, left + 64 - skipX) {
                    let code = ((x - left + skipX) / 7 + (y - top + skipY) * 3) % 4
                    let index = (y * 64 + x) * 4
                    if code < 2 {
                        let color: [UInt8] = code == 0 ? [0x56, 0x34, 0x12] : [0xEF, 0xCD, 0xAB]
                        expected.replaceSubrange(index..<index + 3, with: color)
                    } else if code == 3 {
                        for lane in 0..<3 { expected[index + lane] = 255 - background[index + lane] }
                    }
                } }
                XCTAssertEqual(try renderer.render(state).pixels, expected,
                               "depth \(depth), cursor \(left),\(top), skip \(skipX),\(skipY)")
            }
        }
    }

    func testCapturedCursorImageColorsAndGeometryStayImmutableAtVRAMEnd() throws {
        let card = try configured(), renderer = try renderer(card)
        let base = ATIRage128Pro.vramSize - 16
        try set(card, 0x260, UInt32(base))
        try set(card, 0x268, 63 << 16 | 63)
        try set(card, 0x26C, 0x123456)
        try set(card, 0x270, 0xABCDEF)
        try set(card, 0x50, 0x0301_0600)
        card.vram[base + 15] = 1 // Last XOR bit: the only visible pixel selects color 1.
        let state = try XCTUnwrap(card.displayState())
        let original = try renderer.render(state).pixels
        XCTAssertEqual(Array(original.prefix(8)), [0xEF, 0xCD, 0xAB, 255, 0, 0, 0, 255])
        XCTAssertTrue(renderer.capture(state))
        card.vram[base + 15] = 0
        try set(card, 0x270, 0xFFFFFF)
        try set(card, 0x264, 1 << 16 | 1)
        XCTAssertEqual(try XCTUnwrap(try renderer.renderCaptured()).pixels, original)
        let next = try XCTUnwrap(card.displayState())
        let later = try renderer.render(next).pixels
        XCTAssertNotEqual(later, original)
        XCTAssertTrue(renderer.capture(next))
        XCTAssertEqual(try XCTUnwrap(try renderer.renderCaptured()).pixels, later)
    }
}
