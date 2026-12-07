import Foundation

/// Heathrow's sound cell with a Screamer (AWACS-family) codec: the output side.
///
/// Five 32-bit little-endian registers, 16 bytes apart at Heathrow +0x14000. Layout and bit
/// meanings follow the hardware description in the Linux AWACS driver's header
/// (sound/ppc/awacs.h; a driver, not an emulator):
///   +0x00 sound control   bits 10–8 select the sample rate; bits 11 and 12 (error, port
///                         change) are status flags cleared by writing one
///   +0x10 codec control   bits 21–12 codec register number, bits 11–0 its new value;
///                         bit 24 reads set while the codec is busy (never, here)
///   +0x20 codec status    bit 22 valid, bits 15–12 codec revision, bit 3 headphones plugged in
///   +0x30 clipping count  (reads zero)
///   +0x40 byte swap       bit 0: samples are little-endian
/// Codec registers used: 1 (bit 7 mutes the speaker, bit 9 the headphone/line output),
/// 2 (headphone attenuation) and 4 (speaker attenuation): left in bits 9–6, right in bits
/// 3–0, 1.5 dB per step.
///
/// Samples arrive from DBDMA channel 8 as 16-bit signed stereo frames. What is modeled is
/// one listener at the internal speaker, or at the line output while the speaker is muted.
/// Not modeled: sound input (the input channel records silence), the codec's analogue
/// loop-through and input gain, recalibration, and the error and port-change interrupts.
public final class SoundCodec {
    /// Raw register contents by slot (offset / 16). Slots past the five above only store.
    var registers = [UInt32](repeating: 0, count: 16)
    /// Codec registers 0–7 as last written through codec control.
    public private(set) var codecRegisters = [UInt16](repeating: 0, count: 8)
    /// Codec revision reported in the status register (model choice: 3 = Screamer).
    static let revision: UInt32 = 3
    static let rates = [44100, 29400, 22050, 17640, 14700, 11025, 8820, 7350]

    /// Frames per second selected by the sound control register.
    public var sampleRate: Int { Self.rates[Int((registers[0] >> 8) & 7)] }
    /// Called when the guest selects another sample rate.
    public var onRateChange: ((Int) -> Void)?
    /// Receives what the listener hears: interleaved stereo samples and their rate.
    public var output: (([Int16], Int) -> Void)?
    /// Frames played since power-on, and the largest sample magnitude among them (diagnostics).
    public private(set) var framesPlayed = 0
    public private(set) var peak = 0
    /// Diagnostic trace of register writes.
    public var trace: ((String) -> Void)?

    private var partialFrame: [UInt8] = []

    public init() {}

    /// Hard reset: registers clear and a frame cut off mid-way is dropped. Wiring is kept.
    public func reset() {
        let rate = sampleRate
        registers = [UInt32](repeating: 0, count: 16)
        codecRegisters = [UInt16](repeating: 0, count: 8)
        partialFrame = []
        if sampleRate != rate { onRateChange?(sampleRate) }
    }

    func read(slot: Int) -> UInt32 {
        switch slot {
        case 2: return 0x0040_0000 | Self.revision << 12 // valid, no headphones
        case 3: return 0
        default: return registers[slot]
        }
    }

    func write(slot: Int, _ value: UInt32) {
        trace?("write +\(String(slot * 16, radix: 16)) = \(String(value, radix: 16))")
        switch slot {
        case 0:
            let rate = sampleRate
            registers[0] = value & ~0x1800 // nothing ever sets the error or port-change flags
            if sampleRate != rate { onRateChange?(sampleRate) }
        case 1:
            registers[1] = value & ~0x0100_0000 // the command completes at once
            let number = Int((value >> 12) & 0x3FF)
            if number < 8 { codecRegisters[number] = UInt16(value & 0xFFF) }
        case 2, 3: break // read-only
        default: registers[slot] = value
        }
    }

    /// Linear gain of each channel at the listener's output.
    var gains: (left: Float, right: Float) {
        let control = codecRegisters[1]
        let attenuation: UInt16
        if control & 0x80 == 0 { attenuation = codecRegisters[4] }
        else if control & 0x200 == 0 { attenuation = codecRegisters[2] }
        else { return (0, 0) }
        func gain(_ steps: UInt16) -> Float { Float(pow(10, -1.5 * Double(steps & 15) / 20)) }
        return (gain(attenuation >> 6), gain(attenuation))
    }

    /// DBDMA channel 8: the next bytes of the output stream.
    public func dmaOutput(_ bytes: [UInt8]) {
        let data = partialFrame + bytes
        let frames = data.count / 4
        partialFrame = Array(data[(frames * 4)...])
        guard frames > 0 else { return }
        let littleEndian = registers[4] & 1 != 0, gains = gains
        var samples = [Int16](repeating: 0, count: frames * 2)
        for k in 0..<(frames * 2) {
            let first = data[k * 2], second = data[k * 2 + 1]
            let raw = Int16(bitPattern: littleEndian ? UInt16(second) << 8 | UInt16(first) : UInt16(first) << 8 | UInt16(second))
            let value = Int16((Float(raw) * (k & 1 == 0 ? gains.left : gains.right)).rounded())
            samples[k] = value
            peak = max(peak, abs(Int(value)))
        }
        framesPlayed += frames
        output?(samples, sampleRate)
    }
}
