import AVFoundation
import os

/// Host playback of the guest's sound output through the default output device.
///
/// The emulation thread hands over each block of frames as the guest's DMA channel finishes
/// it. Emulation usually runs faster than real time, so `play` holds the emulation thread
/// while more than one block (plus 50 ms) is still waiting to be heard: while the guest plays
/// sound it runs in real time, and otherwise at full speed. When emulation is slower than
/// real time the queue runs dry and the gaps are heard as silence.
final class AudioOutput: @unchecked Sendable {
    private struct Queue {
        var samples: [Int16] = []   // interleaved stereo
        var head = 0
        var rendered = 0, missing = 0
        var waiting = false
        /// When the device first found the queue dry, and when frames last arrived (uptime, ns).
        var dryAt: UInt64? = nil, lastArrival: UInt64 = 0
        var frames: Int { (samples.count - head) / 2 }
    }
    private let queue = OSAllocatedUnfairLock(initialState: Queue())
    private let consumed = DispatchSemaphore(value: 0)
    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private var rate = 0
    private var failed = false
    /// Largest sample magnitude seen at the mixer's output (nil unless `measureMixer` was called).
    private let mixerPeak = OSAllocatedUnfairLock(initialState: Float?.none)
    var log: (String) -> Void = { print($0) }

    /// Frames handed to the host device, frames of silence heard inside a running sound because
    /// the queue was dry, and the peak at the mixer output if `measureMixer` was called.
    var report: String {
        let (rendered, missing) = queue.withLock { ($0.rendered, $0.missing) }
        let peak = mixerPeak.withLock { $0 }.map { ", mixer peak \($0)" } ?? ""
        return "host audio: \(rendered) frames played, \(missing) frames of gaps\(peak)"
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
        queue.withLock { $0.samples = []; $0.head = 0; $0.waiting = false }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2) else { return false }
        let queue = self.queue
        let consumed = self.consumed
        let node = AVAudioSourceNode(format: format) { silence, _, frameCount, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard buffers.count == 2, let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let wanted = Int(frameCount)
            let (available, wake) = queue.withLock { q -> (Int, Bool) in
                let n = min(wanted, q.frames)
                for k in 0..<n {
                    left[k] = Float(q.samples[q.head + 2 * k]) / 32768
                    right[k] = Float(q.samples[q.head + 2 * k + 1]) / 32768
                }
                q.head += 2 * n
                q.rendered += n
                if n < wanted && q.dryAt == nil { q.dryAt = DispatchTime.now().uptimeNanoseconds }
                let wake = q.waiting && n > 0
                if wake { q.waiting = false }
                return (n, wake)
            }
            if wake { consumed.signal() }
            for k in available..<wanted { left[k] = 0; right[k] = 0 }
            silence.pointee = ObjCBool(available == 0)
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
    func play(_ samples: [Int16], rate: Int) {
        if failed { return }
        // The engine stops by itself when the output device changes; start it again then.
        if (rate != self.rate || !engine.isRunning) && !start(rate) { return }
        queue.withLock { q in
            let now = DispatchTime.now().uptimeNanoseconds
            // Dry since the previous block of the same sound (blocks less than 250 ms apart): a gap was heard.
            if let dry = q.dryAt, now - q.lastArrival < 250_000_000, now > dry { q.missing += Int(now - dry) * rate / 1_000_000_000 }
            q.dryAt = nil; q.lastArrival = now
            // Compact only on the producer, never in the host audio callback.
            if q.head > 65536 { q.samples.removeFirst(q.head); q.head = 0 }
            q.samples.append(contentsOf: samples)
        }
        let limit = samples.count / 2 + rate / 20
        let deadline = DispatchTime.now() + .seconds(1)
        while DispatchTime.now() < deadline && engine.isRunning {
            let waiting = queue.withLock { q in
                q.waiting = q.frames > limit
                return q.waiting
            }
            if !waiting { break }
            _ = consumed.wait(timeout: min(deadline, .now() + .milliseconds(50)))
        }
        queue.withLock { $0.waiting = false }
    }
}
