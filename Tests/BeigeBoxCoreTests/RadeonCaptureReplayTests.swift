import XCTest
@testable import BeigeBoxCore

/// Offline diagnostics: BEIGEBOX_RADEON_REPLAY is a capture prefix, without .json.
/// Guest RAM/GART and in-flight host uploads are not present in these captures.
final class RadeonCaptureReplayTests: XCTestCase {
    private struct Capture: Decodable {
        let kind: String?
        let opcode: Int?
        let body: [UInt32]?
        let offset: Int?
        let value: UInt32?
        let registers: [UInt32]
        let primitives: UInt64
        let rectangles: UInt64
    }

    private func restore(_ prefix: String) throws -> (ATIRadeon7000, Capture, Data) {
        let state = try JSONDecoder().decode(Capture.self, from: Data(contentsOf:
            URL(fileURLWithPath: prefix + ".json")))
        let bytes = try Data(contentsOf: URL(fileURLWithPath: prefix + ".vram"))
        XCTAssertEqual(state.registers.count, 0x4000)
        XCTAssertEqual(bytes.count, ATIRadeon7000.vramSize)
        guard state.registers.count == 0x4000, bytes.count == ATIRadeon7000.vramSize else {
            throw EmulationError.configuration("Incomplete Radeon replay capture")
        }
        let card = ATIRadeon7000(agp: true)
        // Packed surface writes update separate offset/pitch registers. Restore those
        // first, then the independently captured values, not in ascending order.
        for offset in [0x1428, 0x142C] { card.put(offset, state.registers[offset / 4]) }
        for i in state.registers.indices where i * 4 != 0x1428 && i * 4 != 0x142C {
            card.put(i * 4, state.registers[i])
        }
        bytes.copyBytes(to: card.vram, count: bytes.count)
        card.primitives3D = state.primitives
        card.rectangles = state.rectangles
        return (card, state, bytes)
    }

    private func replay(_ card: ATIRadeon7000, _ state: Capture) throws {
        // Some rendering paths recover from memory-read errors, so also fail the
        // test on an uncaptured system-memory access rather than silently using zero.
        card.systemMemory = { address in
            XCTFail(String(format: "Replay requires uncaptured guest RAM at 0x%08X", address))
            throw EmulationError.configuration("Replay requires guest RAM")
        }
        if state.kind == "register" {
            let offset = try XCTUnwrap(state.offset), value = try XCTUnwrap(state.value)
            guard offset == 0x143C || offset == 0x1598 else {
                throw EmulationError.configuration("Replay supports rectangle triggers, not in-flight host uploads")
            }
            try card.writeCommandRegister(offset, value, request: nil)
        } else {
            try card.executePacket3(XCTUnwrap(state.opcode), XCTUnwrap(state.body), request: nil)
        }
    }

    func testReplayRestoresSeparatePitchAndMatchesCapturedResult() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let prefix = directory.appendingPathComponent("draw").path
        let card = ATIRadeon7000(agp: true)
        card.put(0x16E8, 0x1FFF_1FFF)
        card.put(0x142C, 1 << 22)
        card.put(0x1408, 96) // Differs from the packed register's 64-byte pitch.
        card.put(0x146C, 0x52F0_36D2)
        card.put(0x147C, 0xFF12_3456)
        try Data().write(to: URL(fileURLWithPath: prefix))
        try card.writeCommandRegister(0x1598, 2 << 16 | 2, request: prefix)
        let (restored, state, _) = try restore(prefix)
        XCTAssertEqual(restored.reg(0x1408), 96)
        try replay(restored, state)
        let expected = try Data(contentsOf: URL(fileURLWithPath: prefix + ".after.vram"))
        XCTAssertEqual(Data(bytes: restored.vram, count: ATIRadeon7000.vramSize), expected)
        let post = try JSONDecoder().decode(Capture.self, from: Data(contentsOf:
            URL(fileURLWithPath: prefix + ".after.json")))
        XCTAssertEqual((0..<0x4000).map { restored.reg($0 * 4) }, post.registers)
        XCTAssertEqual(restored.rectangles, post.rectangles)
        XCTAssertEqual(restored.primitives3D, post.primitives)
    }

    func testReplayExternalCapture() throws {
        guard let prefix = ProcessInfo.processInfo.environment["BEIGEBOX_RADEON_REPLAY"] else {
            throw XCTSkip("Set BEIGEBOX_RADEON_REPLAY to a saved capture prefix")
        }
        let (card, state, before) = try restore(prefix)
        let display = card.displayState()
        try replay(card, state)
        let after = Data(bytes: card.vram, count: ATIRadeon7000.vramSize)
        var changed = 0, first: Int?, last: Int?, scanoutChanged = 0
        for i in before.indices where before[i] != after[i] {
            changed += 1
            if first == nil { first = i }
            last = i
            if let display, display.depth == 6 {
                let relative = i - display.start
                if relative >= 0, relative / display.pitch < display.height,
                   relative % display.pitch < display.width * 4 { scanoutChanged += 1 }
            }
        }
        print("Radeon replay: changed bytes=\(changed), first=\(first.map { String($0, radix: 16) } ?? "none"), last=\(last.map { String($0, radix: 16) } ?? "none"), 32-bit scanout changed bytes=\(scanoutChanged)")
        let expectedPath = prefix + ".after.vram"
        if FileManager.default.fileExists(atPath: expectedPath) {
            let expected = try Data(contentsOf: URL(fileURLWithPath: expectedPath))
            XCTAssertEqual(after == expected, true, "Replayed VRAM differs from captured result")
        } else {
            print("Radeon replay: no captured after-state; this is diagnostic output, not a correctness oracle")
        }
    }
}
