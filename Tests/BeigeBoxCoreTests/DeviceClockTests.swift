import XCTest
@testable import BeigeBoxCore

/// The raster and CUDA's periodic deadlines measured in elapsed guest time.
final class DeviceClockTests: XCTestCase {
    private func machine(illegal: Bool = false) throws -> Machine {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 0x20000)
        try machine.bus.write(0, value: illegal ? 0 : 0x4800_0000) // branch to self, or illegal
        machine.cpu.pc = 0
        machine.cpu.msr = 0
        return machine
    }

    /// A step that takes an exception retires nothing but still consumes guest time, so the
    /// raster must advance with it. Driving the raster from `retired` stalled the display
    /// whenever the guest was taking exceptions.
    func testRasterAdvancesOnExceptionTime() throws {
        let machine = try machine(illegal: true)
        let frame = Int(machine.video.instructionsPerFrame)
        // Vertical blanking is the last ~4% of a frame (height / (height + height / 24 + 1)).
        let intoBlanking = frame - frame / 100
        try machine.run(intoBlanking)
        XCTAssertEqual(machine.cpu.retired, 0)
        XCTAssertEqual(machine.cpu.elapsedCycles, UInt64(intoBlanking))
        XCTAssertTrue(machine.video.inVerticalBlank, "the raster did not move during exception time")
    }

    /// Executed and skipped guest time put the raster in the same place.
    func testRasterPositionMatchesBetweenExecutionAndIdle() throws {
        let executed = try machine(), skipped = try machine()
        let frame = Int(executed.video.instructionsPerFrame)
        for fraction in [4, 3, 2] {
            let step = frame / fraction
            try executed.run(step)
            skipped.idle(step)
            XCTAssertEqual(executed.video.inVerticalBlank, skipped.video.inVerticalBlank)
            XCTAssertEqual(executed.cpu.elapsedCycles, skipped.cpu.elapsedCycles)
        }
    }

    /// One frame of guest time is one blanking edge, whether it is executed or skipped.
    func testOneBlankingEdgePerFrameOfGuestTime() throws {
        let machine = try machine()
        machine.video.registers[0x18 / 4] = 0x02
        let frame = Int(machine.video.instructionsPerFrame)
        try machine.run(frame)
        XCTAssertTrue(machine.video.interruptAsserted)
        machine.video.registers[0x18 / 4] = 0x02
        XCTAssertFalse(machine.video.interruptAsserted)
        machine.idle(frame)
        XCTAssertTrue(machine.video.interruptAsserted)
    }

    /// CUDA's autopoll deadline keeps the overshoot of a long batch instead of restarting
    /// from zero, so the average poll rate does not drift with the caller's batch size.
    func testAutopollDeadlineKeepsOvershoot() throws {
        let via = VIA6522()
        let cuda = Cuda(via: via)
        cuda.instructionsPerSecond = 3_000_000
        try via.write(offset: 0, width: 1, value: 0x30)  // TACK and TIP negated
        try via.write(offset: 2, width: 1, value: 0x30)  // host drives TACK and TIP
        try via.write(offset: 11, width: 1, value: 0x0C) // shift in, external clock
        let period = cuda.instructionsPerSecond / 90
        cuda.tick(period + period / 2)
        XCTAssertEqual(cuda.pollTimer, period / 2, "the overshoot past the deadline was discarded")
        cuda.tick(period - period / 2 - 1)
        XCTAssertEqual(cuda.pollTimer, period - 1)
        cuda.tick(1)
        XCTAssertEqual(cuda.pollTimer, 0)
    }

    private func pacedChannel(bytesPerSecond: Int) -> DBDMAChannel {
        let channel = DBDMAChannel()
        channel.cyclesPerSecond = 33_410_000
        channel.bytesPerSecond = bytesPerSecond
        channel.writeControl(0x8000_8000) // RUN: the channel becomes ACTIVE
        return channel
    }

    /// Audio byte credit is exact integer arithmetic over guest time: a hundredth of a
    /// guest second at 44.1 kHz stereo is exactly 1764 bytes.
    func testAudioCreditIsExactOverGuestTime() {
        let channel = pacedChannel(bytesPerSecond: 176_400)
        channel.accrue(33_410_000 / 100)
        XCTAssertEqual(channel.credit, 1764)
        XCTAssertEqual(channel.creditPhase, 0)
    }

    /// The same elapsed guest time yields the same bytes however the caller divides it,
    /// because the sub-byte remainder is carried across calls.
    func testAudioCreditIsPartitionInvariant() {
        let bulk = pacedChannel(bytesPerSecond: 176_400)
        let single = pacedChannel(bytesPerSecond: 176_400)
        let cycles = 33_410_000 / 100
        bulk.accrue(cycles)
        for _ in 0..<cycles { single.accrue(1) }
        XCTAssertEqual(single.credit, bulk.credit)
        XCTAssertEqual(single.creditPhase, bulk.creditPhase)
    }

    /// A single cycle earns a fraction of a byte, which is remembered rather than lost.
    func testAudioCreditKeepsFractionOfAByte() {
        let channel = pacedChannel(bytesPerSecond: 176_400)
        channel.accrue(1)
        XCTAssertEqual(channel.credit, 0)
        XCTAssertEqual(channel.creditPhase, 176_400)
        channel.reset()
        XCTAssertEqual(channel.creditPhase, 0)
        XCTAssertEqual(channel.credit, 0)
    }

    /// A guest second of skipped time must play a guest second of audio. One bulk advance
    /// granted the channel its 65,536-byte credit cap once, so a rested guest's sound came
    /// out short; the skip is now taken a frame at a time.
    func testASecondOfSkippedTimePlaysASecondOfAudio() throws {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20)
        try machine.heathrow.write(offset: 0x10, width: 4, value: UInt32(0xF300_0000).byteSwapped)
        try machine.heathrow.write(offset: 0x04, width: 2, value: 0x0600) // memory space and bus master
        func set(_ offset: UInt32, _ value: UInt32) throws {
            try machine.heathrow.memoryWrite(0xF300_0000 + offset, width: 4, value: value.byteSwapped)
        }
        func descriptor(_ at: UInt32, _ words: [UInt32]) throws {
            for (k, w) in words.enumerated() { try machine.bus.write(at + UInt32(k * 4), value: w.byteSwapped) }
        }
        // Ten 100 ms blocks of 44.1 kHz stereo frames, then STOP: exactly one guest second.
        for block in 0..<10 {
            try descriptor(0x1000 + UInt32(block * 16), [0x0000_0000 | 4410 * 4, 0x4000, 0, 0])
        }
        try descriptor(0x1000 + 160, [0x7000_0000, 0, 0, 0])
        try set(0x14000, 0x11)      // 44.1 kHz
        try set(0x880C, 0x1000)     // command pointer
        try set(0x8800, 0x8000_8000) // RUN
        machine.idle(machine.cuda.instructionsPerSecond)
        XCTAssertEqual(machine.heathrow.sound.framesPlayed, 44_100)
        XCTAssertEqual(machine.cpu.retired, 0, "skipped time must not be counted as work")
    }

    /// The guest processor's speed (`--cpu-speed`) is the number of instructions between two
    /// ticks of the time base. A faster guest does more work in a guest second; the second
    /// itself stays a second for everything that keeps time: the time base, the VIA timers,
    /// the raster, CUDA and the sound channel.
    func testAGuestSecondIsASecondAtEveryProcessorSpeed() throws {
        for perTick: UInt32 in [2, 3, 4] {
            let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20,
                                      instructionsPerTimeBaseTick: perTick)
            let second = 16_705_000 * Int(perTick)
            XCTAssertEqual(machine.cuda.instructionsPerSecond, second)
            XCTAssertEqual(machine.video.instructionsPerFrame, UInt64(second / 60))
            // Executed instructions: a branch to itself, 1,000 ticks' worth.
            try machine.bus.write(0, value: 0x4800_0000)
            machine.cpu.pc = 0
            machine.cpu.msr = 0
            try machine.run(1000 * Int(perTick))
            XCTAssertEqual(machine.cpu.timeBase, 1000, "\(perTick) instructions a tick")
            // Sound: ten 100 ms blocks of 44.1 kHz stereo frames, then STOP.
            try machine.heathrow.write(offset: 0x10, width: 4, value: UInt32(0xF300_0000).byteSwapped)
            try machine.heathrow.write(offset: 0x04, width: 2, value: 0x0600)
            func set(_ offset: UInt32, _ value: UInt32) throws {
                try machine.heathrow.memoryWrite(0xF300_0000 + offset, width: 4, value: value.byteSwapped)
            }
            for block in 0..<11 {
                let words: [UInt32] = block < 10 ? [4410 * 4, 0x4000, 0, 0] : [0x7000_0000, 0, 0, 0]
                for (k, w) in words.enumerated() {
                    try machine.bus.write(0x1000 + UInt32(block * 16 + k * 4), value: w.byteSwapped)
                }
            }
            try set(0x14000, 0x11); try set(0x880C, 0x1000); try set(0x8800, 0x8000_8000)
            // Both VIA timers, counting down from 0xFFFF at 783,360 Hz.
            let via = machine.heathrow.via
            for register: UInt32 in [4, 5, 8, 9] { try via.write(offset: register, width: 1, value: 0xFF) }
            let ticksBefore = machine.cpu.timeBase
            machine.idle(second)
            XCTAssertEqual(machine.cpu.timeBase - ticksBefore, 16_705_000, "\(perTick) instructions a tick")
            XCTAssertEqual(machine.heathrow.sound.framesPlayed, 44_100, "\(perTick) instructions a tick")
            let expected = UInt32(UInt16.max &- UInt16(truncatingIfNeeded: 783_360))
            for low: UInt32 in [4, 8] {
                let counter = try via.read(offset: low + 1, width: 1) << 8 | via.read(offset: low, width: 1)
                XCTAssertEqual(counter, expected, "VIA timer at \(low), \(perTick) instructions a tick")
            }
        }
    }
}
