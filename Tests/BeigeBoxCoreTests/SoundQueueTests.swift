import XCTest
@testable import BeigeBoxCore

/// The queue between the sound chip and the host's sound device, and the sample clock the
/// host keeps for the chip. Sizes are Mac OS X Server's: 1,024-frame blocks at 22,050 frames
/// a second (trace of 2026-12-11); the host takes 256 frames at a time.
final class SoundQueueTests: XCTestCase {
    private let lead = 1764 // 80 ms

    /// Frames `first`..<`first + count` of a sound whose n-th frame is n + 1 on the left and
    /// its negative on the right (so that silence, 0, is never a frame of it).
    private func block(_ first: Int, _ count: Int) -> [Int16] {
        var samples: [Int16] = []
        for k in first..<first + count {
            let value = Int16(k % 30000 + 1)
            samples.append(value)
            samples.append(-value)
        }
        return samples
    }

    /// What the host hears in its next `frames` frames: the left channel, 0 for silence.
    private func hear(_ queue: inout SoundQueue, _ frames: Int) -> [Int] {
        var left = [Float](repeating: 9, count: frames), right = [Float](repeating: 9, count: frames)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                guard let left = l.baseAddress, let right = r.baseAddress else {
                    XCTFail("Missing sound buffer")
                    return
                }
                _ = queue.render(frames: frames, left: left, right: right)
            }
        }
        XCTAssertEqual(left, right.map { -$0 }, "both channels, and nothing left unwritten")
        return left.map { Int(($0 * 32768).rounded()) }
    }

    /// The host's device runs for `frames` frames, 256 at a time, while blocks arrive at the
    /// frame times given (a block is in the queue for the first quantum that starts at or
    /// after its time).
    private func play(_ queue: inout SoundQueue, frames: Int, arrivals: [(at: Int, block: [Int16])]) -> [Int] {
        var heard: [Int] = [], pending = arrivals[...]
        for time in stride(from: 0, to: frames, by: 256) {
            while let next = pending.first, next.at <= time { queue.push(next.block); pending.removeFirst() }
            heard += hear(&queue, 256)
        }
        return heard
    }

    func testASoundStartsOneLeadAfterItsFirstBlock() {
        var queue = SoundQueue(rate: 22050, lead: lead)
        XCTAssertEqual(SoundQueue(rate: 22050).lead, lead)
        XCTAssertEqual(hear(&queue, 256), [Int](repeating: 0, count: 256))
        queue.push(block(0, 1024))
        let heard = (0..<12).flatMap { _ in hear(&queue, 256) }
        XCTAssertEqual(Array(heard[..<lead]), [Int](repeating: 0, count: lead))
        XCTAssertEqual(Array(heard[lead..<lead + 1024]), Array(1...1024))
        XCTAssertEqual(Array(heard[(lead + 1024)...]), [Int](repeating: 0, count: 3072 - lead - 1024))
        XCTAssertEqual([queue.rendered, queue.missing, queue.dropped, queue.frames], [1024, 0, 0, 0])
        XCTAssertFalse(queue.playing)
    }

    /// A block may come as much as the lead late — the emulation thread sleeps between
    /// passes, and draws — without a frame of silence inside the sound.
    func testBlocksThatComeLateWithinTheLeadLeaveNoGap() throws {
        var queue = SoundQueue(rate: 22050, lead: lead)
        let late = [0, 700, 1400, 300, 1500, 0, 900, 1500, 1500, 100, 0, 1300]
        let arrivals = late.enumerated().map { (at: ($0.offset + 1) * 1024 + $0.element, block: block($0.offset * 1024, 1024)) }
        let heard = play(&queue, frames: 16 * 1024, arrivals: arrivals)
        let first = try XCTUnwrap(heard.firstIndex { $0 != 0 })
        XCTAssertEqual(first, 1024 + lead)
        XCTAssertEqual(Array(heard[first..<first + 12 * 1024]), Array(1...12 * 1024))
        XCTAssertEqual([queue.rendered, queue.missing], [12 * 1024, 0])
    }

    /// One block later than the lead is one pause, counted, after which the lead is there
    /// again for the blocks that follow it.
    func testALateBlockIsOnePauseAndTheLeadIsBuiltAgain() {
        var queue = SoundQueue(rate: 22050, lead: lead)
        // The fourth block is 3,000 frames late; the chip's clock was held up with it, so the
        // rest follow at their usual distance, some of them late within the lead again.
        let times = [1024, 2048, 3072, 7096, 8120 + 1400, 9144, 10168 + 1500, 11192]
        let arrivals = times.enumerated().map { (at: $0.element, block: block($0.offset * 1024, 1024)) }
        let heard = play(&queue, frames: 20 * 1024, arrivals: arrivals)
        let sound = heard.drop { $0 == 0 }.reversed().drop { $0 == 0 }.reversed()
        XCTAssertEqual(sound.filter { $0 != 0 }, Array(1...8 * 1024), "every frame, in order")
        let silent = sound.filter { $0 == 0 }.count
        XCTAssertEqual(Array(sound.dropFirst(3 * 1024).prefix(silent)), [Int](repeating: 0, count: silent), "one pause, after the third block")
        XCTAssertGreaterThan(silent, 3000 - 256)
        XCTAssertLessThanOrEqual(silent, 3000 + 256)
        XCTAssertEqual(queue.missing, silent)
    }

    func testSilenceAfterASoundIsNotAGap() {
        var queue = SoundQueue(rate: 22050, lead: lead)
        queue.push(block(0, 1024))
        _ = play(&queue, frames: 2 * 22050, arrivals: [(at: 22050, block: block(1024, 1024))])
        XCTAssertEqual([queue.rendered, queue.missing], [2048, 0])
    }

    func testWhatTheHostDoesNotTakeIsDroppedOldestFirst() {
        var queue = SoundQueue(rate: 22050, lead: 256, capacity: 1000)
        queue.push(block(0, 600)); queue.push(block(600, 600))
        XCTAssertEqual([queue.frames, queue.dropped], [1000, 200])
        XCTAssertEqual(hear(&queue, 256), [Int](repeating: 0, count: 256))
        XCTAssertEqual(hear(&queue, 4), [201, 202, 203, 204])
        queue.push(block(1200, 3000)) // longer than the queue: its last 1,000 frames are kept
        XCTAssertEqual(queue.frames, 1000)
        XCTAssertEqual(hear(&queue, 2), [3201, 3202])
    }

    /// The correction to the sample clock: none before a sound starts, then towards one lead
    /// in the queue as each block arrives, half a percent at most.
    func testTrimSteersTheQueueTowardsOneLead() {
        var queue = SoundQueue(rate: 22050, lead: 1000)
        queue.push(block(0, 2000))
        XCTAssertEqual(queue.trim, 0)
        _ = hear(&queue, 1000); _ = hear(&queue, 1500) // the lead, then all but 500 frames
        queue.push(block(2000, 2000))
        XCTAssertEqual(queue.trim, 0.0025, accuracy: 1e-9, "half a lead short: the chip is to run faster")
        queue.push(block(4000, 2000))
        XCTAssertEqual(queue.trim, -0.005, accuracy: 1e-9, "far too much queued: slower, by the most allowed")
    }

    func testSampleClockCountsBytesInHostTime() {
        var clock = SoundClock()
        var now: UInt64 = 5_000_000_000
        XCTAssertEqual(clock.bytes(now: now, rate: 44100), 0, "the first asking only sets the clock")
        now += 10_000_000
        XCTAssertEqual(clock.bytes(now: now, rate: 44100), 1764)
        var total = 0
        for _ in 0..<1000 { now += 1_000_000; total += clock.bytes(now: now, rate: 44100) } // 176.4 bytes each time
        XCTAssertEqual(Double(total), 176_400, accuracy: 1)
        now += 150_000_000
        XCTAssertEqual(clock.bytes(now: now, rate: 44100), 0, "a channel that was stopped, or a host that was held up")
        now += 10_000_000
        XCTAssertEqual(clock.bytes(now: now, rate: 22050), 882)
        now += 10_000_000
        XCTAssertEqual(clock.bytes(now: now, rate: 44100, trim: 0.005), 1772)
        XCTAssertEqual(clock.bytes(now: now - 1, rate: 44100), 0, "a clock that went back")
    }
}
