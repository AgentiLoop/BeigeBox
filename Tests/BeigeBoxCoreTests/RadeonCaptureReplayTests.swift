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
    func testWatchedCaptureSkipsOffscreenDrawAndReplaysMatchingDraw() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let prefix = directory.appendingPathComponent("draw").path
        let card = ATIRadeon7000(agp: true)
        card.put(0x16E8, 0x1FFF_1FFF)
        card.put(0x142C, 1 << 22)
        card.put(0x146C, 0x52F0_36D2)
        card.put(0x147C, 0xFF12_3456)
        let request = try JSONSerialization.data(withJSONObject: ["watchStart": 4, "watchLength": 4])
        try request.write(to: URL(fileURLWithPath: prefix))
        try card.writeCommandRegister(0x1598, 1 << 16 | 1, request: prefix)
        XCTAssertEqual(card.vram[0], 0x56) // Off-target draw still executes.
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: prefix)), request)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix + ".json"))
        // Repeating a draw with no byte changes must also leave the request armed.
        try card.writeCommandRegister(0x1598, 1 << 16 | 1, request: prefix)
        XCTAssertTrue(FileManager.default.fileExists(atPath: prefix))
        try card.writeCommandRegister(0x1594, 1 << 16, request: prefix)
        try card.writeCommandRegister(0x1598, 1 << 16 | 1, request: prefix)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix))
        let (restored, state, before) = try restore(prefix)
        XCTAssertEqual(Array(before.prefix(8)), [0x56, 0x34, 0x12, 0xFF, 0, 0, 0, 0])
        XCTAssertEqual(state.rectangles, 2)
        try replay(restored, state)
        let expected = try Data(contentsOf: URL(fileURLWithPath: prefix + ".after.vram"))
        XCTAssertEqual(Data(bytes: restored.vram, count: ATIRadeon7000.vramSize), expected)
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf:
            URL(fileURLWithPath: prefix + ".json"))) as? [String: Any])
        XCTAssertEqual(metadata["watchStart"] as? Int, 4)
        XCTAssertEqual(metadata["watchLength"] as? Int, 4)
    }

    func testWatchBoundsValidationAndLastVRAMByte() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let prefix = directory.appendingPathComponent("draw").path
        let card = ATIRadeon7000()
        let size = ATIRadeon7000.vramSize
        for (start, length) in [(-1, 1), (0, 0), (size, 1), (size - 1, 2), (0, Int.max)] {
            try JSONSerialization.data(withJSONObject: ["watchStart": start, "watchLength": length])
                .write(to: URL(fileURLWithPath: prefix))
            XCTAssertThrowsError(try card.captureDraw(request: prefix, command: [:]) {
                XCTFail("Invalid watch must be rejected before executing")
            })
            XCTAssertTrue(FileManager.default.fileExists(atPath: prefix))
        }
        try JSONSerialization.data(withJSONObject: ["watchStart": size - 1, "watchLength": 1])
            .write(to: URL(fileURLWithPath: prefix))
        try card.captureDraw(request: prefix, command: [:]) { card.vram[size - 1] = 0xAB }
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix))
        let after = try Data(contentsOf: URL(fileURLWithPath: prefix + ".after.vram"))
        XCTAssertEqual(after.last, 0xAB)
    }

    func testWatchedCaptureRetainsErrorEvenWithoutMatchingChange() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let prefix = directory.appendingPathComponent("draw").path
        let card = ATIRadeon7000()
        try JSONSerialization.data(withJSONObject: ["watchStart": 4, "watchLength": 4])
            .write(to: URL(fileURLWithPath: prefix))
        XCTAssertThrowsError(try card.executePacket3(0x9A, [], request: prefix)) { error in
            XCTAssertTrue(String(describing: error).contains("too short"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix))
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf:
            URL(fileURLWithPath: prefix + ".after.json"))) as? [String: Any])
        XCTAssertTrue((metadata["error"] as? String)?.contains("too short") == true)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: prefix + ".vram")),
                       try Data(contentsOf: URL(fileURLWithPath: prefix + ".after.vram")))
    }



    // Reduced from cycle-4's headless Tiger boot capture: the first watched
    // scanout write copied a uniform tiled backing store to the linear CRTC.
    // This preserves observed emulator output, not a hardware correctness oracle.
    func testObservedTigerBootCopyKeepsAlphaInScanoutHighByte() throws {
        let card = ATIRadeon7000(agp: true)
        let source = 0x599000, destination = 0x8000, count = 1600 * 900 * 4
        card.put(0x1428, 0x5900_1664)
        card.put(0x142C, 0x1900_0020)
        card.put(0x146C, 0x52CC_36FB)
        card.put(0x15D0, 2)
        card.put(0x15D4, 2)
        card.put(0x16CC, 0xFFFF_FFFF)
        card.put(0x16E8, 0x1FFF_1FFF)
        card.put(0x16F0, 0x0384_0640)
        card.put(0x50, 0x0331_0600)
        card.put(0x200, 0x00C7_010C)
        card.put(0x208, 0x0383_03AB)
        card.put(0x224, UInt32(destination))
        card.put(0x22C, 0xC8)
        // The back buffer holds AD 6B 42 FF; the copy to scanout does not swap it
        // (DP_SRC_ENDIAN applies to bus sources only). Uniform source: no tile geometry.
        let sourcePixel: [UInt8] = [0xAD, 0x6B, 0x42, 0xFF]
        let scanoutPixel: [UInt8] = [0xAD, 0x6B, 0x42, 0xFF]
        for i in 0..<(1600 * 904 * 4) { card.vram[source + i] = sourcePixel[i & 3] }
        card.vram[destination - 1] = 0x5A
        card.vram[destination + count] = 0xA5
        try card.writeCommandRegister(0x1598, 0x0640_0384, request: nil)
        let display = try XCTUnwrap(card.displayState())
        XCTAssertEqual(display.start, destination)
        XCTAssertEqual(display.pitch, 6400)
        XCTAssertEqual(display.width, 1600)
        XCTAssertEqual(display.height, 900)
        let expected = Data((0..<count).map { scanoutPixel[$0 & 3] })
        XCTAssertTrue(Data(bytes: card.vram + destination, count: count) == expected)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram + 675968, count: 4)), scanoutPixel)
        XCTAssertEqual(card.vram[destination - 1], 0x5A)
        XCTAssertEqual(card.vram[destination + count], 0xA5)
        XCTAssertEqual(card.rectangles, 1)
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
