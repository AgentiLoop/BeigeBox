import AVFoundation
import BeigeBoxCore
import os

/// Host playback of the guest's sound output through the default output device.
///
/// Three threads have a part in it and none waits for another. The emulation thread hands
/// over each block of frames as the guest's DMA channel finishes it (`play`) and goes on.
/// The host's sound thread takes frames out of the queue between them as its device asks
/// (`SoundQueue.render`). And the sound chip's sample clock is the host's (`clock`,
/// `SoundClock`), not the guest's: the channel finishes its blocks at the rate the listener
/// hears them, whether the processor is emulated faster than real time or at half of it.
///
/// Until 2026-12-11 the emulation thread was the clock: blocks were finished in guest time,
/// and `play` held that thread while more than a block was waiting. A guest slower than real
/// time then left a gap after every block (Mac OS X Server at `--cpu-speed 4.5`, live log of
/// that day: 55,849 frames of gaps in 281,304 played).
final class AudioOutput: @unchecked Sendable {
    private let queue = OSAllocatedUnfairLock(initialState: SoundQueue(rate: 44100))
    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private var rate = 0
    private var failed = false
    /// Emulation thread only: the chip's one sample clock as each of its two DMA channels,
    /// output and input, has read it.
    private var sampleClocks = [SoundClock(), SoundClock()]
    /// Largest sample magnitude seen at the mixer's output (nil unless `measureMixer` was called).
    private let mixerPeak = OSAllocatedUnfairLock(initialState: Float?.none)
    var log: (String) -> Void = { print($0) }

    /// Frames handed to the host device, frames of silence heard inside a running sound because
    /// its next block came late, and the peak at the mixer output if `measureMixer` was called.
    var report: String {
        let (rendered, missing, dropped) = queue.withLock { ($0.rendered, $0.missing, $0.dropped) }
        let peak = mixerPeak.withLock { $0 }.map { ", mixer peak \($0)" } ?? ""
        return "host audio: \(played + rendered) frames played, \(gaps + missing) frames of gaps"
            + (lost + dropped > 0 ? ", \(lost + dropped) frames not taken by the host" : "") + peak
    }
    /// The same counts from the queues of earlier sample rates.
    private var played = 0, gaps = 0, lost = 0

    /// Diagnostic: watch what leaves the engine's mixer.
    func measureMixer() {
        let peak = mixerPeak
        peak.withLock { $0 = 0 }
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
            guard let data = buffer.floatChannelData else { return }
            var top: Float = 0
            for channel in 0..<Int(buffer.format.channelCount) {
                for k in 0..<Int(buffer.frameLength) { top = max(top, abs(data[channel][k])) }
            }
            let loudest = top
            peak.withLock { $0 = max($0 ?? 0, loudest) }
        }
    }

    private func start(_ rate: Int) -> Bool {
        engine.stop()
        if let node { engine.detach(node) }
        queue.withLock { q in
            played += q.rendered; gaps += q.missing; lost += q.dropped
            q = SoundQueue(rate: rate)
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2) else { return false }
        let queue = self.queue
        let node = AVAudioSourceNode(format: format) { silence, _, frameCount, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard buffers.count == 2, let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let heard = queue.withLockUnchecked { $0.render(frames: Int(frameCount), left: left, right: right) }
            silence.pointee = ObjCBool(heard == 0)
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        self.node = node
        do { try engine.start() } catch {
            failed = true
            log("SOUND: no host audio output (\(error.localizedDescription)); the guest's sound is discarded")
            return false
        }
        self.rate = rate
        log("SOUND: host audio output started at \(rate) Hz")
        return true
    }

    /// Emulation thread: the next frames (interleaved stereo) at `rate` frames per second.
    /// Returns at once; the frames are heard one lead later (`SoundQueue`).
    func play(_ samples: [Int16], rate: Int) {
        if failed { return }
        // The engine stops by itself when the output device changes; start it again then.
        if (rate != self.rate || !engine.isRunning) && !start(rate) { return }
        queue.withLock { $0.push(samples) }
    }

    /// Emulation thread: bytes of sound the chip has moved through one of its channels (0
    /// output, 1 input), at `rate` frames per second, since that channel last asked; nil when
    /// there is no host device to keep its clock.
    func clock(rate: Int, channel: Int) -> Int? {
        if failed { return nil }
        let trim = queue.withLock { $0.trim }
        return sampleClocks[channel].bytes(now: DispatchTime.now().uptimeNanoseconds, rate: rate, trim: trim)
    }

    /// Lets this device's clock pace the machine's sound channels: output, and input with it
    /// (which records silence), since the chip has one sample clock for both.
    func keepClock(of machine: Machine) {
        let sound = machine.heathrow.sound
        for channel in 0...1 {
            machine.heathrow.dbdma[8 + channel].hostCredit = { [unowned sound] in self.clock(rate: sound.sampleRate, channel: channel) }
        }
    }
}
