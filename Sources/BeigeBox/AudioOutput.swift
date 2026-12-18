import AVFoundation
import BeigeBoxCore
import os

/// Host playback of the guest's sound output through the default output device.
///
/// DMA and the guest mixer share guest time. Advancing DMA on host time instead can
/// consume buffers before the guest fills them, even with no host queue underruns.
/// The host stretches playback to follow measured guest progress, keeping pitch intact.
/// The emulation thread queues samples without waiting for the audio thread.
final class AudioOutput: @unchecked Sendable {
    private let queue = OSAllocatedUnfairLock(initialState: SoundQueue(rate: 44100))
    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private var rate = 0
    private var failed = false
    /// Keep DMA in guest time so the guest mixer and its playback cursor agree.
    /// Adapt host playback tempo instead of consuming buffers ahead of the guest.
    private let tempo = AVAudioUnitTimePitch()
    private var lastHostTime: UInt64?
    private var lastGuestCycles: UInt64 = 0
    private var playbackRate = 1.0
    private var blockFrames = 0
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

    init() {
        engine.attach(tempo)
    }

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
        engine.disconnectNodeOutput(tempo)
        engine.connect(node, to: tempo, format: format)
        engine.connect(tempo, to: engine.mainMixerNode, format: format)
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

    /// Emulation thread, when the machine has stopped: release the host's output device.
    func stop() {
        engine.stop()
        failed = true // no later frames restart it
    }

    /// Emulation thread: the next frames (interleaved stereo) at `rate` frames per second.
    /// Returns at once; the frames are heard one lead later (`SoundQueue`).
    func play(_ samples: [Int16], rate: Int) {
        if failed { return }
        // The engine stops by itself when the output device changes; start it again then.
        if (rate != self.rate || !engine.isRunning) && !start(rate) { return }
        blockFrames = samples.count / 2
        queue.withLock { $0.push(samples) }
    }

    /// Observe guest progress at DMA service points without replacing its sample clock.
    private func follow(cycles: UInt64, cyclesPerSecond: Int) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard let previous = lastHostTime, cycles >= lastGuestCycles,
              now > previous, now - previous < 250_000_000 else {
            lastHostTime = now
            lastGuestCycles = cycles
            return
        }
        let elapsed = Double(now - previous) / 1e9
        guard elapsed >= 0.05 else { return }
        let speed = Double(cycles - lastGuestCycles) / Double(cyclesPerSecond) / elapsed
        lastHostTime = now
        lastGuestCycles = cycles
        // Whole DMA blocks make occupancy swing by one block between arrivals.
        // Target its midpoint rather than treating the newest block as excess latency.
        playbackRate += 0.25 * (max(0.25, min(2, speed)) - playbackRate)
        let correction = queue.withLock { q in
            q.playing ? max(-0.1, min(0.1, Double(q.frames - q.lead - blockFrames / 2) / Double(q.rate))) : 0
        }
        tempo.rate = Float(max(0.25, min(2, playbackRate + correction)))
    }

    /// Returning nil leaves both DMA channels on their deterministic guest-time clock.
    func keepClock(of machine: Machine) {
        machine.heathrow.dbdma[8].hostCredit = { [unowned machine] in
            self.follow(cycles: machine.cpu.elapsedCycles, cyclesPerSecond: machine.cuda.instructionsPerSecond)
            return nil
        }
        machine.heathrow.dbdma[9].hostCredit = nil
    }
}
