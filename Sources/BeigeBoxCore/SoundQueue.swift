import Foundation

/// What lies between the sound chip and the host's sound device: the frames the guest has
/// played and the host has not yet heard. The emulation thread adds each block as the guest's
/// DMA channel finishes it (`push`); the host's sound thread takes them out (`render`).
/// Neither waits for the other. Not thread-safe by itself: the owner holds a lock around both.
///
/// Blocks arrive whole, one descriptor at a time (1,024 frames from Mac OS X Server, 8,192
/// from the ROM's chime), and never exactly when the last one ends: the emulation thread
/// sleeps between passes, draws, compiles. So a sound is started one `lead` after its first
/// block arrives; if the guest keeps to the sample clock, that much is then still queued
/// each time the next block comes, and it may come that late without being heard. When the
/// queue does run dry in the middle of a sound, playback stops and the lead is built again
/// from the next block, so that one late block costs one pause and not a click at every
/// block after it. (The lead before a start is ../MacXT's SoundBuffer and ../Macxine's
/// ClassicAudio; both count what is queued, which suits their steady trickle of samples and
/// not blocks that are each longer than the lead.)
public struct SoundQueue: Sendable {
    /// Frames a second, and the frames of silence between a sound's first block and its start.
    public let rate: Int
    public let lead: Int
    private var ring: [Int16]       // interleaved stereo
    private var head = 0, count = 0 // in samples
    public private(set) var playing = false
    /// Frames of silence still to render before the sound waiting in the queue starts.
    private var countdown: Int? = nil
    /// Frames of silence heard since the queue ran dry, while that may still be a gap inside
    /// a sound (up to a quarter of a second) and not the silence after one.
    private var starved: Int? = nil
    /// Frames handed to the host, frames of silence heard inside a sound because its next
    /// block was late, and frames thrown away because the host did not take them (2 s queued).
    public private(set) var rendered = 0, missing = 0, dropped = 0
    /// Correction for the sample clock that paces the guest's channel (`SoundClock`): how
    /// much faster it should run, as a fraction, for the queue to hold one lead when a block
    /// arrives. The host's clock and its sound device's are two crystals; half a percent
    /// either way is far more than they differ by and less than anyone hears.
    public private(set) var trim = 0.0

    public var frames: Int { count / 2 }

    public init(rate: Int, lead: Int? = nil, capacity: Int? = nil) {
        self.rate = rate
        self.lead = lead ?? rate * 2 / 25 // 80 ms
        ring = [Int16](repeating: 0, count: 2 * max(1, capacity ?? rate * 2))
    }

    /// Emulation thread: the next frames the guest played, interleaved stereo.
    public mutating func push(_ samples: [Int16]) {
        guard samples.count >= 2 else { return }
        if playing {
            trim = 0.005 * max(-1, min(1, Double(lead - frames) / Double(max(1, lead))))
        } else if countdown == nil {
            countdown = lead
            trim = 0
        }
        let incoming = min(samples.count & ~1, ring.count)
        let overflow = count + incoming - ring.count
        if overflow > 0 {
            head = (head + overflow) % ring.count
            count -= overflow
            dropped += overflow / 2
        }
        var tail = (head + count) % ring.count
        for k in (samples.count & ~1) - incoming..<(samples.count & ~1) {
            ring[tail] = samples[k]
            tail = tail + 1 == ring.count ? 0 : tail + 1
        }
        count += incoming
    }

    /// Host sound thread: the next `wanted` frames for the device, silence where there are
    /// none. Returns how many of them are the guest's. Allocates nothing.
    @discardableResult
    public mutating func render(frames wanted: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) -> Int {
        var filled = 0
        if !playing, let wait = countdown {
            filled = min(wait, wanted)
            silence(filled, at: 0, left, right)
            guard wait <= wanted else { countdown = wait - filled; return 0 }
            countdown = nil
            playing = true
            if let gap = starved { missing += gap; starved = nil }
        }
        guard playing else { silence(wanted, at: 0, left, right); return 0 }
        let available = min(wanted - filled, frames)
        for k in 0..<available {
            let at = (head + 2 * k) % ring.count
            left[filled + k] = Float(ring[at]) / 32768
            right[filled + k] = Float(ring[at + 1]) / 32768
        }
        head = (head + 2 * available) % ring.count
        count -= 2 * available
        rendered += available
        filled += available
        if filled < wanted {
            // Dry. Whether this is a late block or the end of the sound, the next block says.
            playing = false
            starved = 0
            silence(wanted - filled, at: filled, left, right)
        }
        return available
    }

    private mutating func silence(_ frames: Int, at start: Int, _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>) {
        guard frames > 0 else { return }
        (left + start).update(repeating: 0, count: frames)
        (right + start).update(repeating: 0, count: frames)
        if let heard = starved { starved = heard + frames > rate / 4 ? nil : heard + frames }
    }
}

/// The sound chip's sample clock, kept by the host's clock instead of the guest's.
///
/// The chip takes frames from the guest's DMA channel at its sample rate, and the guest's
/// driver refills its buffers as the channel finishes them. Clocked by guest time, a guest
/// that runs slower than real time — Mac OS X Server at `--cpu-speed 4.5` under load ran at
/// half of it (live log of 2026-12-11: 451 million instructions every six seconds) — plays
/// its sound slower than the host's device takes it, and every block is followed by a gap.
/// Clocked by the host, the channel finishes its blocks when the listener needs them however
/// fast the processor is emulated, as a real sound chip does beside a slow processor.
public struct SoundClock: Sendable {
    private var last: UInt64? = nil
    private var owed = 0.0
    public init() {}

    /// Bytes of 16-bit stereo sound the chip has taken since it was last asked, at `now`
    /// nanoseconds of host time. Nothing for a stretch of more than a tenth of a second: the
    /// channel was not running, or the emulation thread was held up, and the guest, which
    /// did not run either, is not to find a burst of its buffers played behind its back.
    public mutating func bytes(now: UInt64, rate: Int, trim: Double = 0) -> Int {
        defer { last = now }
        guard let last, now > last, now - last <= 100_000_000 else { owed = 0; return 0 }
        let exact = Double(now - last) / 1e9 * Double(rate * 4) * (1 + trim) + owed
        let whole = Int(exact)
        owed = exact - Double(whole)
        return whole
    }
}
