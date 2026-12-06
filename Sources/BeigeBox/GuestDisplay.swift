import AppKit
import Metal
import MetalKit
import BeigeBoxCore

/// Live guest display: runs the Machine on a background thread and presents
/// the emulated ATI Rage CRTC image in a Metal window (nearest-neighbour,
/// aspect-preserving). Closing the window or Command-Q stops emulation.
final class GuestFrame: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: (width: Int, height: Int, pixels: [UInt8])?
    var status = "starting"
    var stop = false
    func publish(_ f: (width: Int, height: Int, pixels: [UInt8])?) { lock.lock(); frame = f; lock.unlock() }
    func latest() -> (width: Int, height: Int, pixels: [UInt8])? { lock.lock(); defer { lock.unlock() }; return frame }
}

@MainActor
final class GuestDisplay: NSObject, MTKViewDelegate, NSWindowDelegate {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var texture: MTLTexture?
    private let shared: GuestFrame
    private var window: NSWindow?

    init(device: MTLDevice, shared: GuestFrame) throws {
        self.device = device
        self.shared = shared
        guard let queue = device.makeCommandQueue() else { throw EmulationError.configuration("No Metal command queue") }
        self.queue = queue
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct V { float4 position [[position]]; float2 uv; };
        vertex V guestVertex(uint id [[vertex_id]]) {
            float2 p[4] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1) };
            V v; v.position = float4(p[id], 0, 1); v.uv = float2((p[id].x + 1) / 2, (1 - p[id].y) / 2); return v;
        }
        fragment float4 guestFragment(V in [[stage_in]], texture2d<float> image [[texture(0)]]) {
            constexpr sampler s(filter::nearest, address::clamp_to_edge);
            return image.sample(s, in.uv);
        }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "guestVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "guestFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let menu = NSMenu(), item = NSMenuItem(), sub = NSMenu()
        sub.addItem(withTitle: "Quit BeigeBox", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = sub; menu.addItem(item); app.mainMenu = menu
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "BeigeBox — Power Macintosh G3"
        window.contentAspectRatio = NSSize(width: 4, height: 3)
        let view = MTKView(frame: window.contentView!.bounds, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.preferredFramesPerSecond = 30
        view.delegate = self
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        app.activate(ignoringOtherApps: true)
        app.run()
    }

    func windowWillClose(_ notification: Notification) {
        shared.stop = true
        NSApplication.shared.terminate(nil)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        window?.title = "BeigeBox — Power Macintosh G3 — \(shared.status)"
        guard let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor,
              let command = queue.makeCommandBuffer() else { return }
        if let frame = shared.latest() {
            if texture?.width != frame.width || texture?.height != frame.height {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: frame.width,
                                                                 height: frame.height, mipmapped: false)
                texture = device.makeTexture(descriptor: d)
            }
            frame.pixels.withUnsafeBytes {
                texture?.replace(region: MTLRegionMake2D(0, 0, frame.width, frame.height), mipmapLevel: 0,
                                 withBytes: $0.baseAddress!, bytesPerRow: frame.width * 4)
            }
        }
        if let encoder = command.makeRenderCommandEncoder(descriptor: pass) {
            if let texture {
                encoder.setRenderPipelineState(pipeline)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            encoder.endEncoding()
        }
        command.present(drawable)
        command.commit()
    }
}
