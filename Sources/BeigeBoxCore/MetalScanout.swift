import Foundation
import Metal

/// The card's scanout on the GPU. The fragment shader does the colour-table lookup, the
/// 4/8/15/16/24/32-bit unpacking and the hardware cursor for every pixel it draws, straight
/// from the bytes of video memory, so no RGBA picture is ever built on the processor.
///
/// One pipeline serves both ways of looking at the guest's screen. The live window
/// (`GuestDisplay`) draws a captured frame: the emulation thread copies what the CRTC is
/// showing into a buffer that belongs to the GPU (`capture`), and the window draws from that
/// copy (`encodeCaptured`), never from memory the guest is still writing. `render(...)` draws
/// video memory itself into an offscreen texture and reads it back — a GPU path that needs no
/// window, which `--screenshot` uses and which the tests compare against `ATIRage.snapshot()`,
/// the processor's version of the same scanout. Two implementations of one picture are only
/// safe while something checks that they agree, which is what those tests are for.
public final class MetalScanout: @unchecked Sendable {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    /// Video memory itself as a Metal buffer, over the emulation's own pages
    /// (`ATIRage.vramAlignment` is what makes the pages mappable). Only `render` draws from
    /// it, and it waits for the GPU before it returns, so nothing writes while the GPU reads.
    private let vram: MTLBuffer
    private let vramSize: Int
    /// A frame for the window: a copy of video memory laid out as video memory is, and how
    /// many command buffers still draw from it.
    private final class Frame: @unchecked Sendable {
        let buffer: MTLBuffer
        var inFlight = 0
        init(_ buffer: MTLBuffer) { self.buffer = buffer }
    }
    /// Three, so that one can be with the GPU and one waiting to be drawn while the
    /// emulation fills the third.
    private let frames: [Frame]
    private let lock = NSLock()
    private var latest: (frame: Int, state: DisplayState)?

    public init(device: MTLDevice, vram pointer: UnsafeMutablePointer<UInt8>, size: Int) throws {
        self.device = device
        self.vramSize = size
        guard let queue = device.makeCommandQueue() else {
            throw EmulationError.configuration("No Metal command queue")
        }
        self.queue = queue
        guard let vram = device.makeBuffer(bytesNoCopy: UnsafeMutableRawPointer(pointer), length: size,
                                           options: .storageModeShared, deallocator: nil) else {
            throw EmulationError.configuration("No Metal buffer over the card's video memory")
        }
        self.vram = vram
        var frames: [Frame] = []
        for _ in 0..<3 {
            guard let buffer = device.makeBuffer(length: size, options: .storageModeShared) else {
                throw EmulationError.configuration("No Metal buffer for the window's frames")
            }
            frames.append(Frame(buffer))
        }
        self.frames = frames
        let library = try device.makeLibrary(source: Self.shader(vramSize: size), options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "guestVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "guestFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    /// The scanout of a card, over that card's own video memory.
    public convenience init(device: MTLDevice, video: ATIRage) throws {
        try self.init(device: device, vram: video.vram, size: ATIRage.vramSize)
    }

    /// A Radeon that draws on Metal: its pictures are captured on its own queue (`capture`).
    private var radeon: ATIRadeon7000?

    /// Capture the Radeon's pictures on the GPU, in order with its drawing.
    public convenience init(device: MTLDevice, radeon: ATIRadeon7000) throws {
        try self.init(device: device, vram: radeon.vram, size: ATIRadeon7000.vramSize)
        self.radeon = radeon
    }

    /// Emulation thread. Take a picture of the framebuffer and cursor for the window, which
    /// keeps drawing its previous picture until this one is ready.
    ///
    /// A Radeon drawing on Metal has it copied by the GPU, on the queue its drawing runs on:
    /// the copy comes after every triangle and rectangle the guest has queued, so the
    /// picture is of the drawing finished — a copy by the processor could catch the GPU
    /// halfway through it — and the emulation thread neither copies nor waits. Other cards
    /// are copied by the processor while the emulation thread owns video memory.
    public func capture(_ state: DisplayState) -> Bool {
        let free: Int? = lock.withLock {
            guard let free = frames.indices.first(where: { $0 != latest?.frame && frames[$0].inFlight == 0 }) else { return nil }
            frames[free].inFlight += 1 // until filled
            return free
        }
        guard let free else { return false }
        let frame = frames[free]
        var ranges = [(low: state.start, high: state.start + state.pitch * state.height)]
        if state.cursorVisible {
            ranges.append((state.cursorBase, state.cursorBase + (state.cursorARGB != 0 ? 64 * 256 : 1024)))
        }
        if let gpu = radeon?.metal3D,
           gpu.snapshot(ranges, into: frame.buffer, completed: { [self] in
               lock.withLock { frame.inFlight -= 1; latest = (free, state) }
           }) {
            return true
        }
        radeon?.syncMetal("capture")
        for range in ranges {
            let from = min(max(0, range.low), vramSize), length = min(max(0, range.high - range.low), vramSize - from)
            guard length > 0 else { continue }
            memcpy(frame.buffer.contents() + from, vram.contents() + from, length)
        }
        lock.withLock { frame.inFlight -= 1; latest = (free, state) }
        return true
    }

    /// Draw the frame last captured into `pass`, and return the state it was captured with;
    /// nil, having drawn nothing, before the first capture. The frame is kept from being
    /// captured over until `command` has completed, so the caller must commit `command`.
    public func encodeCaptured(pass: MTLRenderPassDescriptor, command: MTLCommandBuffer,
                               width: Int, height: Int) -> DisplayState? {
        let taken: (frame: Frame, state: DisplayState)? = lock.withLock {
            guard let latest else { return nil }
            frames[latest.frame].inFlight += 1
            return (frames[latest.frame], latest.state)
        }
        guard let taken else { return nil }
        let frame = taken.frame
        command.addCompletedHandler { [lock] _ in lock.withLock { frame.inFlight -= 1 } }
        encode(taken.state, from: frame.buffer, pass: pass, command: command, width: width, height: height)
        return taken.state
    }

    /// Draw a screen held in `memory` into `pass`, centred in a target of `width` × `height`
    /// points at the largest scale that keeps its shape (a window whose aspect ratio already
    /// matches gets the whole drawable; a mode change the window has not caught up with is
    /// letterboxed rather than stretched).
    private func encode(_ state: DisplayState, from memory: MTLBuffer, pass: MTLRenderPassDescriptor,
                        command: MTLCommandBuffer, width: Int, height: Int) {
        guard state.width > 0, state.height > 0, width > 0, height > 0 else { return }
        let scale = min(Double(width) / Double(state.width), Double(height) / Double(state.height))
        let shown = (width: (Double(state.width) * scale).rounded(), height: (Double(state.height) * scale).rounded())
        // Every target pixel is overwritten when there are no letterbox bars.
        if shown.width == Double(width) && shown.height == Double(height) {
            pass.colorAttachments[0].loadAction = .dontCare
        }
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setViewport(MTLViewport(originX: ((Double(width) - shown.width) / 2).rounded(.down),
                                        originY: ((Double(height) - shown.height) / 2).rounded(.down),
                                        width: shown.width, height: shown.height, znear: 0, zfar: 1))
        var screen = Self.parameters(state)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBuffer(memory, offset: 0, index: 0)
        encoder.setFragmentBytes(&screen, length: screen.count * 4, index: 1)
        encoder.setFragmentBytes(state.palette, length: state.palette.count, index: 2)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }

    /// The guest's screen as BGRA8 bytes, drawn by the GPU from video memory as it stands
    /// into an offscreen texture of `width` × `height` (the guest's own size by default) and
    /// read back. Same pipeline as the window, no window needed.
    public func render(_ state: DisplayState, width: Int? = nil, height: Int? = nil) throws -> (width: Int, height: Int, pixels: [UInt8]) {
        let w = max(1, width ?? state.width), h = max(1, height ?? state.height)
        return try offscreen(width: w, height: h) { pass, command in
            encode(state, from: vram, pass: pass, command: command, width: w, height: h)
        }
    }

    /// The frame last captured as BGRA8 bytes at the guest's own size — the picture the
    /// window shows — or nil before the first capture.
    public func renderCaptured() throws -> (width: Int, height: Int, pixels: [UInt8])? {
        guard let state = lock.withLock({ latest?.state }) else { return nil }
        return try offscreen(width: state.width, height: state.height) { pass, command in
            _ = encodeCaptured(pass: pass, command: command, width: state.width, height: state.height)
        }
    }

    private func offscreen(width w: Int, height h: Int,
                           _ draw: (MTLRenderPassDescriptor, MTLCommandBuffer) -> Void) throws -> (width: Int, height: Int, pixels: [UInt8]) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                  width: w, height: h, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor),
              let command = queue.makeCommandBuffer() else {
            throw EmulationError.configuration("No Metal render target")
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        draw(pass, command)
        command.commit()
        command.waitUntilCompleted()
        if let error = command.error { throw error }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        pixels.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            texture.getBytes(base, bytesPerRow: w * 4,
                             from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        return (w, h, pixels)
    }


    /// The CRTC and cursor registers the shader reads, in the order of its `Screen` structure.
    private static func parameters(_ state: DisplayState) -> [UInt32] {
        [UInt32(state.width), UInt32(state.height), UInt32(state.depth), UInt32(state.start),
         UInt32(state.pitch), UInt32(state.dacMask), state.eightBitDAC ? 1 : 0,
         state.cursorVisible ? 1 : 0, UInt32(state.cursorBase), UInt32(state.cursorLeft),
         UInt32(state.cursorTop), UInt32(state.cursorSkipX), UInt32(state.cursorSkipY),
         state.cursorColor0, state.cursorColor1, state.cursorPlanar ? 1 : 0, UInt32(state.cursorARGB)]
    }

    private static func shader(vramSize: Int) -> String {
        """
        #include <metal_stdlib>
        using namespace metal;
        struct V { float4 position [[position]]; float2 uv; };
        // The CRTC and cursor registers the emulation publishes once a frame.
        struct Screen {
            uint width, height, depth, start, pitch, dacMask, eightBitDAC;
            uint cursorVisible, cursorBase, cursorLeft, cursorTop, cursorSkipX, cursorSkipY;
            uint cursorColor0, cursorColor1, cursorPlanar, cursorARGB;
        };
        vertex V guestVertex(uint id [[vertex_id]]) {
            float2 p[4] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1) };
            V v; v.position = float4(p[id], 0, 1); v.uv = float2((p[id].x + 1) / 2, (1 - p[id].y) / 2); return v;
        }
        static inline uint load(const device uchar *vram, uint address) {
            return vram[min(address, uint(\(vramSize)) - 1)];
        }
        // Six bits of colour per gun sit in the top of each byte of the table unless the
        // DAC is in eight-bit mode (DAC_CNTL bit 8).
        static inline float3 colour(uchar r, uchar g, uchar b, uint eightBit) {
            float3 c = float3(r, g, b) / 255.0;
            return eightBit != 0 ? c : min(float3(1.0), c * (255.0 / 63.0));
        }
        fragment float4 guestFragment(V in [[stage_in]],
                                      const device uchar *vram [[buffer(0)]],
                                      constant Screen &s [[buffer(1)]],
                                      constant uchar *palette [[buffer(2)]]) {
            uint x = min(uint(in.uv.x * float(s.width)), s.width - 1);
            uint y = min(uint(in.uv.y * float(s.height)), s.height - 1);
            uint row = s.start + y * s.pitch;
            float3 c = float3(0.0);
            if (s.depth == 1) {                       // 4 bits a pixel, high nibble first
                uint byte = load(vram, row + x / 2);
                uint index = ((x & 1) == 0 ? byte >> 4 : byte & 15) * 3;
                c = colour(palette[index], palette[index + 1], palette[index + 2], s.eightBitDAC);
            } else if (s.depth == 2) {                // 8 bits a pixel through the colour table
                uint index = (load(vram, row + x) & s.dacMask) * 3;
                c = colour(palette[index], palette[index + 1], palette[index + 2], s.eightBitDAC);
            } else if (s.depth == 3 || s.depth == 4) { // 5-5-5 and 5-6-5, little-endian
                uint p = load(vram, row + x * 2) | (load(vram, row + x * 2 + 1) << 8);
                // The missing low bits are zero-filled, as the processor's scanout does it
                // (ATIRage.snapshot), so that the two draw one picture: 31 is 248, not 255.
                if (s.depth == 3) c = float3((p >> 10) & 31, (p >> 5) & 31, p & 31) * 8.0 / 255.0;
                else c = float3(((p >> 11) & 31) * 8, ((p >> 5) & 63) * 4, (p & 31) * 8) / 255.0;
            } else if (s.depth == 5) {                // 24 bits a pixel, blue first
                uint a = row + x * 3;
                c = float3(load(vram, a + 2), load(vram, a + 1), load(vram, a)) / 255.0;
            } else {                                  // 32 bits a pixel, blue first
                uint a = row + x * 4;
                c = float3(load(vram, a + 2), load(vram, a + 1), load(vram, a)) / 255.0;
            }
            // Both cursors are 64 × 64. Codes 0/1 select colours, 2 is transparent,
            // and 3 inverts. Rage 128 stores MSB-first mask/source planes per row;
            // mach64 packs two-bit pixels, low bits first.
            if (s.cursorVisible != 0 && x >= s.cursorLeft && y >= s.cursorTop) {
                uint column = x - s.cursorLeft + s.cursorSkipX, line = y - s.cursorTop + s.cursorSkipY;
                if (column < 64 && line < 64 && s.cursorARGB != 0) {
                    // Radeon 32-bit cursor: little-endian ARGB, base already past skipped rows.
                    uint a = s.cursorBase + (line - s.cursorSkipY) * 256 + column * 4;
                    float alpha = float(load(vram, a + 3)) / 255.0;
                    float3 k = float3(load(vram, a + 2), load(vram, a + 1), load(vram, a)) / 255.0;
                    c = mix(c, k, alpha);
                } else if (column < 64 && line < 64) {
                    uint code;
                    if (s.cursorPlanar != 0) {
                        uint address = s.cursorBase + (line - s.cursorSkipY) * 16 + column / 8;
                        uint bit = 7 - (column & 7);
                        code = ((load(vram, address) >> bit) & 1) * 2
                             + ((load(vram, address + 8) >> bit) & 1);
                    } else {
                        code = (load(vram, s.cursorBase + line * 16 + column / 4) >> ((column & 3) * 2)) & 3;
                    }
                    if (code == 3) c = float3(1.0) - c;
                    else if (code != 2) {
                        uint k = code == 0 ? s.cursorColor0 : s.cursorColor1;
                        c = float3((k >> 24) & 255, (k >> 16) & 255, (k >> 8) & 255) / 255.0;
                    }
                }
            }
            return float4(c, 1.0);
        }
        """
    }
}
