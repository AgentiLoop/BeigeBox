import XCTest
@testable import BeigeBoxCore

/// Sound cell and codec. Register values are those the Beige G3 ROM and Mac OS 8.5 write
/// (trace of 2026-12-07): the ROM plays its startup chime at 44.1 kHz with the speaker at
/// full volume; Mac OS mutes the speaker and plays through the line output, attenuated.
final class SoundTests: XCTestCase {
    private func machine() throws -> Machine {
        let m = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20)
        try m.heathrow.write(offset: 0x10, width: 4, value: UInt32(0xF300_0000).byteSwapped)
        try m.heathrow.write(offset: 0x04, width: 2, value: 0x0600) // memory space and bus master
        return m
    }
    /// A 32-bit little-endian register of the sound cell or of DBDMA channel 8.
    private func set(_ m: Machine, _ offset: UInt32, _ value: UInt32) throws {
        try m.heathrow.memoryWrite(0xF300_0000 + offset, width: 4, value: value.byteSwapped)
    }
    private func get(_ m: Machine, _ offset: UInt32) throws -> UInt32 {
        try m.heathrow.memoryRead(0xF300_0000 + offset, width: 4).byteSwapped
    }

    func testStatusReportsAReadyScreamerAndCommandsCompleteAtOnce() throws {
        let m = try machine()
        XCTAssertEqual(try get(m, 0x14020), 0x0040_3000) // valid, revision 3, no headphones
        try set(m, 0x14010, 0x0100_2208) // busy bit set by the writer: codec register 2 = 0x208
        XCTAssertEqual(try get(m, 0x14010) & 0x0100_0000, 0)
        XCTAssertEqual(m.heathrow.sound.codecRegisters[2], 0x208)
        try set(m, 0x14020, 0xFFFF_FFFF)
        XCTAssertEqual(try get(m, 0x14020), 0x0040_3000)
    }

    func testSampleRateFollowsTheControlRegisterAndPacesBothChannels() throws {
        let m = try machine()
        var rates: [Int] = []
        let previous = m.heathrow.sound.onRateChange
        m.heathrow.sound.onRateChange = { rates.append($0); previous?($0) }
        try set(m, 0x14000, 0x11)
        XCTAssertEqual(m.heathrow.sound.sampleRate, 44100)
        try set(m, 0x14000, 0x4211) // rate code 2, port-change interrupt enabled
        XCTAssertEqual(m.heathrow.sound.sampleRate, 22050)
        XCTAssertEqual(rates, [22050])
        XCTAssertEqual(try get(m, 0x14000), 0x4211)
        for k in [8, 9] { XCTAssertEqual(m.heathrow.dbdma[k].bytesPerSecond, 88200) }
        m.reset()
        XCTAssertEqual(m.heathrow.sound.sampleRate, 44100)
        XCTAssertEqual(m.heathrow.dbdma[8].bytesPerSecond, 176400)
    }

    func testFramesAreBigEndianUnlessSwappedAndASplitFrameIsCarried() {
        let codec = SoundCodec()
        var heard: [Int16] = [], rate = 0
        codec.output = { heard += $0; rate = $1 }
        codec.dmaOutput([0x12, 0x34, 0xFF, 0xFE, 0x80]) // one frame and a quarter
        XCTAssertEqual(heard, [0x1234, -2])
        codec.dmaOutput([0x00, 0x7F, 0xFF])
        XCTAssertEqual(heard, [0x1234, -2, -32768, 0x7FFF])
        XCTAssertEqual(rate, 44100)
        codec.write(slot: 4, 1) // byte swap: little-endian samples
        codec.dmaOutput([0x34, 0x12, 0xFE, 0xFF])
        XCTAssertEqual(Array(heard.suffix(2)), [0x1234, -2])
        XCTAssertEqual(codec.framesPlayed, 3)
        XCTAssertEqual(codec.peak, 32768)
    }

    func testAttenuationAndMutesChooseWhatIsHeard() {
        let codec = SoundCodec()
        var heard: [Int16] = []
        codec.output = { samples, _ in heard = samples }
        let frame: [UInt8] = [0x40, 0x00, 0x40, 0x00] // 16384 on both channels
        codec.write(slot: 1, 0x2208)                   // line output: 8 steps down, both sides
        codec.dmaOutput(frame)
        XCTAssertEqual(heard, [16384, 16384], "the speaker is unmuted and at full volume")
        codec.write(slot: 1, 0x19C0)                   // Mac OS: speaker muted, line output on
        codec.write(slot: 1, 0x2244)                   // left 9 steps (13.5 dB), right 4 steps (6 dB)
        codec.dmaOutput(frame)
        XCTAssertEqual(heard, [3463, 8211])
        codec.write(slot: 1, 0x4003)                   // speaker attenuation, while it is muted
        codec.dmaOutput(frame)
        XCTAssertEqual(heard, [3463, 8211])
        codec.write(slot: 1, 0x1280)                   // the ROM after its chime: both muted
        codec.dmaOutput(frame)
        XCTAssertEqual(heard, [0, 0])
    }

    /// The whole path: a DBDMA program on channel 8 is played at the codec's rate, in real
    /// (emulated) time, and its interrupt arrives when the block has been played.
    func testOutputChannelPlaysADescriptorAtTheSampleRate() throws {
        let m = try machine()
        var blocks: [(frames: Int, at: UInt64)] = []
        m.heathrow.sound.output = { samples, _ in blocks.append((samples.count / 2, m.cpu.retired)) }
        func descriptor(_ at: UInt32, _ words: [UInt32]) throws { for (k, w) in words.enumerated() { try m.bus.write(at + UInt32(k * 4), value: w.byteSwapped) } }
        try descriptor(0x1000, [0x0030_0000 | 4410 * 4, 0x2000, 0, 0]) // OUTPUT_MORE, interrupt always: 100 ms of frames
        try descriptor(0x1010, [0x7000_0000, 0, 0, 0])                 // STOP
        for k in 0..<4410 { try m.bus.write(0x2000 + UInt32(k * 4), value: UInt32(k & 0x7FFF) << 16 | 0x0001) }
        try m.bus.write(0x100, value: 0x4800_0000) // the processor idles in a branch to itself
        m.cpu.pc = 0x100
        try set(m, 0x14000, 0x11)
        try set(m, 0x880C, 0x1000)
        try set(m, 0x8800, 0x8000_8000) // RUN
        let tenth = m.cuda.instructionsPerSecond / 10
        try m.run(tenth - 6400)
        XCTAssertTrue(blocks.isEmpty, "the block is not finished before its 100 ms have passed")
        try m.run(12800)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks.first?.frames, 4410)
        XCTAssertEqual(m.heathrow.sound.framesPlayed, 4410)
        XCTAssertEqual(m.heathrow.interruptEvents[0] & (1 << 8), 1 << 8, "sound output DMA interrupt")
        XCTAssertEqual(m.heathrow.dbdma[8].status & 0x0400, 0, "the STOP command ends the program")
    }

    /// With a host that plays the sound, the chip's sample clock is the host's: a block is
    /// finished when the host says its frames have been taken, however much guest time has
    /// passed. (Mac OS X Server ran at half of real time under load, live log of 2026-12-11,
    /// and by guest time every block reached the listener late.)
    func testOutputChannelFollowsTheHostsClockWhenThereIsOne() throws {
        let m = try machine()
        var blocks = 0
        m.heathrow.sound.output = { _, _ in blocks += 1 }
        func descriptor(_ at: UInt32, _ words: [UInt32]) throws { for (k, w) in words.enumerated() { try m.bus.write(at + UInt32(k * 4), value: w.byteSwapped) } }
        for k in 0..<4 { try descriptor(0x1000 + UInt32(k * 16), [0x0000_0000 | 1024 * 4, 0x2000, 0, 0]) } // OUTPUT_MORE, 1,024 frames
        try descriptor(0x1040, [0x7000_0000, 0, 0, 0])                                                    // STOP
        try m.bus.write(0x100, value: 0x4800_0000)
        m.cpu.pc = 0x100
        var taken: Int? = 0, asked = 0
        m.heathrow.dbdma[8].hostCredit = { asked += 1; return taken }
        try set(m, 0x14000, 0x11) // 44,100 frames a second: 23 ms a block by guest time
        try set(m, 0x880C, 0x1000)
        try set(m, 0x8800, 0x8000_8000) // RUN
        let second = m.cuda.instructionsPerSecond
        try m.run(second / 2)
        XCTAssertEqual(blocks, 0, "half a guest second, and the host has taken nothing")
        XCTAssertEqual(Double(asked), 500, accuracy: 5, "asked once a millisecond of guest time")
        func ask(_ times: Int) throws { let until = asked + times; while asked < until { try m.run(64) }; try m.run(640) }
        taken = 1024
        try ask(5)
        XCTAssertEqual(blocks, 1, "4,096 bytes taken finish the first block; 1,024 are towards the next")
        // The emulation thread was held up and the host reports far more than the guest could
        // have refilled: what counts is the block waited for or 50 ms (8,820 bytes), no more.
        taken = 1_000_000
        try ask(1)
        XCTAssertEqual(blocks, 3)
        taken = 0
        try m.run(second / 10)
        XCTAssertEqual(blocks, 3)
        // No host device after all: guest time paces the channel again.
        taken = nil
        try m.run(second / 10)
        XCTAssertEqual(blocks, 4)
        XCTAssertEqual(m.heathrow.dbdma[8].status & 0x0400, 0)
    }
}
