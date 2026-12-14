import XCTest
import Metal
@testable import BeigeBoxCore

/// The GPU's scanout against the processor's. `MetalScanout` (the live window, and
/// `--screenshot`) and `ATIRage.snapshot()` (the tests, and any machine with no Metal device)
/// are two implementations of one picture: the colour table, the 4/8/15/16/24/32-bit unpacking
/// and the hardware cursor, once in a fragment shader and once in Swift. Nothing stops them
/// drifting apart except this comparison, which is why it covers every depth the CRTC offers
/// rather than a sample of them.
final class MetalScanoutTests: XCTestCase {
    private var video = ATIRage()
    private var scanout: MetalScanout?
    /// The smallest screen `displayState()` accepts is 64 × 64.
    private let width = 64, height = 72

    override func setUpWithError() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device on this host") }
        video = ATIRage()
        scanout = try MetalScanout(device: device, video: video)
        // A deterministic screen and colour table: every byte of the picture differs from its
        // neighbours, so a wrong pitch, offset or channel order cannot pass unnoticed.
        for k in 0..<(width * height * 4 + 0x2000) { video.vram[k] = UInt8(truncatingIfNeeded: k * 73 + k / 7) }
        for index in 0..<256 {
            video.palette[index * 3] = UInt8(index)
            video.palette[index * 3 + 1] = UInt8(truncatingIfNeeded: index * 37)
            video.palette[index * 3 + 2] = UInt8(255 - index)
        }
    }

    private func set(_ register: UInt32, _ value: UInt32) {
        video.registers[Int(register) / 4] = value
    }

    /// CRTC_H_TOTAL_DISP, CRTC_V_TOTAL_DISP, CRTC_OFF_PITCH and CRTC_GEN_CNTL, as the Mac OS
    /// driver sets them for a screen at the start of video memory.
    private func programCRTC(depthCode: UInt32) {
        set(0x00, UInt32(width / 8 - 1) << 16)
        set(0x08, UInt32(height - 1) << 16)
        set(0x14, UInt32(width / 8) << 22)
        set(0x1C, 0x0200_0000 | depthCode << 8)
    }

    /// Both pictures of the current screen, the GPU's first.
    private func bothScanouts() throws -> (gpu: [UInt8], cpu: [UInt8]) {
        let state = try XCTUnwrap(video.displayState())
        let gpu = try XCTUnwrap(scanout).render(state)
        let cpu = try XCTUnwrap(video.snapshot())
        XCTAssertEqual([gpu.width, gpu.height], [cpu.width, cpu.height])
        return (gpu.pixels, cpu.pixels)
    }

    /// The depth codes of CRTC_GEN_CNTL: 4, 8, 15, 16, 24 and 32 bits a pixel. The colour
    /// table is addressed in the first two, the pixel carries its own colour in the rest.
    func testGPUDrawsTheSamePictureAsTheProcessorAtEveryDepth() throws {
        for depthCode in UInt32(1)...6 {
            programCRTC(depthCode: depthCode)
            let (gpu, cpu) = try bothScanouts()
            XCTAssertEqual(gpu, cpu, "depth code \(depthCode): GPU and processor differ")
            XCTAssertTrue(gpu.contains { $0 != 0 }, "depth code \(depthCode): nothing was drawn")
        }
    }

    /// A screen that does not start at the beginning of video memory, with a pitch wider than
    /// it (the Mac OS driver keeps its pattern tiles below the visible screen) and a DAC mask.
    func testGPUFollowsTheScreenOffsetPitchAndDACMask() throws {
        programCRTC(depthCode: 2)
        set(0x14, UInt32(width / 8 + 3) << 22 | 0x90) // screen at 0x480, pitch 24 pixels wider
        video.writeRegisterByte(0xC0 + 2, 0x3F)       // DAC_MASK: only the low six index bits
        let (gpu, cpu) = try bothScanouts()
        XCTAssertEqual(gpu, cpu)
    }

    /// The 64 × 64 cursor over the picture: its two colours, the transparent code, the one
    /// that inverts the screen, and the offsets that clip its top-left corner.
    func testGPUDrawsTheHardwareCursorLikeTheProcessor() throws {
        programCRTC(depthCode: 6) // 32 bits a pixel, so the picture under it is unambiguous
        let base = 0x1000
        for row in 0..<64 {
            for group in 0..<16 { video.vram[base + row * 16 + group] = UInt8(truncatingIfNeeded: row * 16 + group &* 11) }
        }
        set(0x60, 0x1122_3300); set(0x64, 0xFFEE_DD00)   // CUR_CLR0/CUR_CLR1
        set(0x68, UInt32(base / 8))                      // CUR_OFFSET
        set(0xD0, 0x80)                                  // GEN_TEST_CNTL: cursor on
        for (left, top, skipX, skipY) in [(10, 4, 0, 0), (0, 0, 7, 3), (40, 10, 1, 0), (2, 1, 0, 9)] {
            set(0x6C, UInt32(top) << 16 | UInt32(left))
            set(0x70, UInt32(skipY) << 16 | UInt32(skipX))
            let (gpu, cpu) = try bothScanouts()
            XCTAssertEqual(gpu, cpu, "cursor at \(left),\(top) skipping \(skipX),\(skipY)")
        }
    }

    /// Six-bit colour values in the table (DAC_CNTL bit 8 clear) are scaled to eight bits.
    /// The GPU rounds that scale and the processor truncates it, so the two may differ by one
    /// step of 255/63 — the only difference between them that is allowed to exist.
    func testSixBitColourTableScalesWithinOneStep() throws {
        programCRTC(depthCode: 2)
        set(0xC4, 0)
        let (gpu, cpu) = try bothScanouts()
        let worst = zip(gpu, cpu).map { abs(Int($0) - Int($1)) }.max() ?? 0
        XCTAssertLessThanOrEqual(worst, 4, "six-bit colour differs by more than one scale step")
        set(0xC4, 0x100)
        let eightBit = try bothScanouts()
        XCTAssertEqual(eightBit.gpu, eightBit.cpu, "eight-bit colour must be exact")
    }

    /// Drawn into a target larger than the screen, the picture keeps its shape: it is centred
    /// and letterboxed, never stretched, and what is left over stays black.
    func testOffscreenRenderCentresAndLetterboxesThePicture() throws {
        programCRTC(depthCode: 2)
        let state = try XCTUnwrap(video.displayState())
        let target = (width: width * 4, height: height * 2) // twice as much room across as down
        let frame = try XCTUnwrap(scanout).render(state, width: target.width, height: target.height)
        XCTAssertEqual([frame.width, frame.height], [target.width, target.height])
        let shown = width * 2, margin = (target.width - shown) / 2
        func pixel(_ x: Int, _ y: Int) -> [UInt8] {
            let o = (y * target.width + x) * 4
            return Array(frame.pixels[o..<(o + 4)])
        }
        for y in [0, target.height / 2, target.height - 1] {
            XCTAssertEqual(pixel(0, y), [0, 0, 0, 255], "left margin at \(y)")
            XCTAssertEqual(pixel(margin - 1, y), [0, 0, 0, 255], "left margin edge at \(y)")
            XCTAssertEqual(pixel(target.width - 1, y), [0, 0, 0, 255], "right margin at \(y)")
        }
        // Inside, every guest pixel covers two by two points of the target.
        let cpu = try XCTUnwrap(video.snapshot())
        for (x, y) in [(0, 0), (1, 3), (width - 1, height - 1)] {
            let expected = Array(cpu.pixels[((y * width + x) * 4)..<((y * width + x) * 4 + 4)])
            for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                XCTAssertEqual(pixel(margin + x * 2 + dx, y * 2 + dy), expected, "guest pixel \(x),\(y) at +\(dx),\(dy)")
            }
        }
    }

    /// What the live window draws is the frame captured for it, not video memory as it stands:
    /// the guest goes on drawing while the GPU reads the copy, and nothing it writes may reach
    /// a picture already captured. The cursor's image, kept outside the picture, is part of
    /// the frame. The next capture shows what was written since.
    func testWindowDrawsTheCapturedFrameWhateverIsWrittenAfterwards() throws {
        let scanout = try XCTUnwrap(scanout)
        XCTAssertNil(try scanout.renderCaptured(), "nothing to draw before the first capture")
        programCRTC(depthCode: 6)
        set(0x14, UInt32(width / 8 + 3) << 22 | 0x90) // screen at 0x480, pitch 24 pixels wider
        let cursor = 0x8000                           // past the last row of the picture
        for k in 0..<1024 { video.vram[cursor + k] = UInt8(truncatingIfNeeded: k &* 11) }
        set(0x60, 0x1122_3300); set(0x64, 0xFFEE_DD00)
        set(0x68, UInt32(cursor / 8)); set(0xD0, 0x80)
        set(0x6C, 4 << 16 | 10)
        let state = try XCTUnwrap(video.displayState())
        let captured = try XCTUnwrap(video.snapshot())
        XCTAssertTrue(scanout.capture(state))
        for k in 0..<(cursor + 1024) { video.vram[k] = ~video.vram[k] }
        XCTAssertEqual(try XCTUnwrap(try scanout.renderCaptured()).pixels, captured.pixels,
                       "a write after the capture reached the window's frame")
        let later = try XCTUnwrap(video.snapshot())
        XCTAssertNotEqual(later.pixels, captured.pixels)
        XCTAssertTrue(scanout.capture(state))
        XCTAssertEqual(try XCTUnwrap(try scanout.renderCaptured()).pixels, later.pixels)
    }

    /// A frame the GPU has not finished drawing from is never captured over. With each of the
    /// three held by a command buffer that has not run, a capture is refused; once those
    /// buffers have completed it succeeds again.
    func testCaptureNeverOverwritesAFrameTheGPUStillDrawsFrom() throws {
        let scanout = try XCTUnwrap(scanout)
        programCRTC(depthCode: 2)
        let state = try XCTUnwrap(video.displayState())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        var held: [MTLCommandBuffer] = []
        for _ in 0..<3 {
            XCTAssertTrue(scanout.capture(state))
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = try XCTUnwrap(scanout.device.makeTexture(descriptor: descriptor))
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            let command = try XCTUnwrap(scanout.queue.makeCommandBuffer())
            XCTAssertNotNil(scanout.encodeCaptured(pass: pass, command: command, width: width, height: height))
            held.append(command)
        }
        XCTAssertFalse(scanout.capture(state), "captured over a frame a command buffer still draws from")
        for command in held { command.commit() }
        for command in held { command.waitUntilCompleted() }
        // Metal reports a completed buffer on a thread of its own.
        let deadline = Date() + 5
        var captured = false
        while !captured && Date() < deadline {
            captured = scanout.capture(state)
            if !captured { usleep(1000) }
        }
        XCTAssertTrue(captured, "no frame was released after its command buffer completed")
    }

    func testCaptureLatencyBenchmark() throws {
        let scanout = try XCTUnwrap(scanout)
        guard ProcessInfo.processInfo.environment["BEIGEBOX_CAPTURE_BENCHMARK"] != nil else {
            throw XCTSkip("Opt-in release capture benchmark")
        }
        video.vram.update(repeating: 0x73, count: ATIRage.vramSize)
        for (w, h) in [(640, 480), (1280, 960), (1920, 1080)] {
            set(0x00, UInt32(w / 8 - 1) << 16)
            set(0x08, UInt32(h - 1) << 16)
            set(0x14, UInt32(w / 8) << 22 | 0x180)
            set(0x1C, 0x0200_0600)
            let state = try XCTUnwrap(video.displayState())
            for _ in 0..<20 { XCTAssertTrue(scanout.capture(state)) }
            var samples: [Double] = []
            for _ in 0..<9 {
                let start = ProcessInfo.processInfo.systemUptime
                for _ in 0..<100 { XCTAssertTrue(scanout.capture(state)) }
                samples.append((ProcessInfo.processInfo.systemUptime - start) * 10)
            }
            let frame = try XCTUnwrap(try scanout.renderCaptured())
            XCTAssertEqual(frame.width, w)
            XCTAssertEqual(frame.height, h)
            XCTAssertEqual(Array(frame.pixels.suffix(4)), [0x73, 0x73, 0x73, 0xFF])
            print("CAPTURE BENCH \(w)x\(h) median \(samples.sorted()[4]) ms/capture")
        }
    }

    

    func testPaced60HzScanoutCost() throws {
        let scanout = try XCTUnwrap(scanout)
        guard ProcessInfo.processInfo.environment["BEIGEBOX_PACED_BENCHMARK"] == "1" else {
            throw XCTSkip("Opt-in release 60 Hz scanout benchmark; not guest animation FPS")
        }
        #if DEBUG
        throw XCTSkip("Timing requires a release build")
        #endif
        video.vram.update(repeating: 0x73, count: ATIRage.vramSize)
        for (w, h) in [(640, 480), (1280, 960), (1920, 1080)] {
            set(0x00, UInt32(w / 8 - 1) << 16)
            set(0x08, UInt32(h - 1) << 16)
            set(0x14, UInt32(w / 8) << 22)
            set(0x1C, 0x0200_0600)
            let state = try XCTUnwrap(video.displayState())
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                       width: w, height: h, mipmapped: false)
            descriptor.usage = .renderTarget
            descriptor.storageMode = .private
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = try XCTUnwrap(scanout.device.makeTexture(descriptor: descriptor))
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            func frame() throws -> Double {
                XCTAssertTrue(scanout.capture(state))
                let command = try XCTUnwrap(scanout.queue.makeCommandBuffer())
                XCTAssertNotNil(scanout.encodeCaptured(pass: pass, command: command, width: w, height: h))
                command.commit()
                command.waitUntilCompleted()
                XCTAssertEqual(command.status, .completed)
                return (command.gpuEndTime - command.gpuStartTime) * 1000
            }
            for _ in 0..<10 { _ = try frame() }
            let frames = 180, interval = 1.0 / 60.0
            var work: [Double] = [], gpu: [Double] = [], missed = 0
            let cpuStart = clock()
            let start = ProcessInfo.processInfo.systemUptime
            for index in 0..<frames {
                let began = ProcessInfo.processInfo.systemUptime
                gpu.append(try frame())
                let finished = ProcessInfo.processInfo.systemUptime
                work.append((finished - began) * 1000)
                let deadline = start + Double(index + 1) * interval
                if finished > deadline { missed += 1 }
                else { Thread.sleep(forTimeInterval: deadline - finished) }
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let cpuSeconds = Double(clock() - cpuStart) / Double(CLOCKS_PER_SEC)
            work.sort(); gpu.sort()
            print("PACED SCANOUT \(w)x\(h): \(Double(frames) / elapsed) frames/s, CPU \(100 * cpuSeconds / elapsed)% of one core, work median \(work[frames / 2]) ms p95 \(work[frames * 95 / 100]) ms, GPU median \(gpu[frames / 2]) ms, missed deadlines \(missed)/\(frames); offscreen, no guest execution or window presentation")
        }
    }

    /// A CRTC that is off has no state to draw: the window, the screenshot and the tests all
    /// stop at the same place rather than showing a stale picture.
    func testRage128SelectedVRAMRendersEveryFirmwareDepthAndImmutableCapture() throws {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20)
        try machine.selectDisplay(.rage128Pro)
        let card = try XCTUnwrap(machine.rage128Pro)
        let memory = machine.displayMemory
        let renderer = try MetalScanout(device: XCTUnwrap(scanout).device, vram: memory.pointer, size: memory.size)
        for (depth, bytes): (Int, [UInt8]) in [(8, [7]), (15, [0, 0x7C]), (16, [0, 0xF8]),
                                             (24, [0, 0, 255]), (32, [0, 0, 255, 0])] {
            try card.setFirmwareMode(width: 64, height: 64, depth: depth)
            try card.setFirmwarePalette(start: 7, colors: [255, 0, 0])
            for pixel in 0..<(64 * 64) {
                for (index, byte) in bytes.enumerated() { card.vram[pixel * bytes.count + index] = byte }
            }
            let state = try XCTUnwrap(machine.displayState())
            let image = try renderer.render(state)
            XCTAssertEqual([image.width, image.height], [64, 64])
            XCTAssertEqual(image.pixels, Array(repeating: [UInt8](arrayLiteral: 0, 0, [15, 16].contains(depth) ? 248 : 255, 255), count: 64 * 64).flatMap { $0 }, "depth \(depth)")
            XCTAssertTrue(renderer.capture(state))
            card.vram.update(repeating: 0, count: state.pitch * state.height)
            XCTAssertEqual(try XCTUnwrap(try renderer.renderCaptured()).pixels, image.pixels)
            XCTAssertNotEqual(try renderer.render(state).pixels, image.pixels)
            XCTAssertEqual(machine.video.vram[0], 0)
        }
    }

    func testDisabledCRTCHasNothingToDraw() throws {
        set(0x1C, 0)
        XCTAssertNil(video.displayState())
        XCTAssertNil(video.snapshot())
    }
}
