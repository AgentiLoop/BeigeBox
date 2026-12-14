import AppKit
import MetalKit
import BeigeBoxCore

/// Host presentation only. No guest framebuffer or video adapter is mapped yet.
@MainActor
final class MetalDisplay: NSObject, MTKViewDelegate, NSWindowDelegate {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let texture: MTLTexture
    private var window: NSWindow?
    private var frames = 0
    private var smokeTest = false
    private var failure: String?
    private var deadline: Timer?
    private let width = 320
    private let height = 240

    init(device: MTLDevice) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else {
            throw EmulationError.configuration("Metal command queue unavailable")
        }
        self.queue = queue
        // Original nearest-pixel presenter, shared by window and readback tests.
        let library = try device.makeLibrary(source: """
        #include <metal_stdlib>
        using namespace metal;
        struct Vertex { float4 position [[position]]; float2 uv; };
        vertex Vertex displayVertex(uint id [[vertex_id]]) {
            float2 p = id == 0 ? float2(-1, -1) : (id == 1 ? float2(3, -1) : float2(-1, 3));
            return { float4(p, 0, 1), float2((p.x + 1) / 2, (1 - p.y) / 2) };
        }
        fragment float4 displayFragment(Vertex in [[stage_in]], texture2d<float> image [[texture(0)]]) {
            uint2 size = uint2(image.get_width(), image.get_height());
            uint2 pixel = min(uint2(in.uv * float2(size)), size - 1);
            return image.read(pixel);
        }
        """, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "displayVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "displayFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let image = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                           width: width, height: height, mipmapped: false)
        image.storageMode = device.hasUnifiedMemory ? .shared : .managed
        image.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: image) else {
            throw EmulationError.configuration("Metal image allocation failed")
        }
        self.texture = texture
        super.init()
        upload(pattern(phase: 0))
    }

    private func pattern(phase: Int) -> [UInt8] {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                pixels[i] = UInt8(truncatingIfNeeded: x + phase) // B
                pixels[i + 1] = UInt8(truncatingIfNeeded: y + phase) // G
                pixels[i + 2] = ((x / 40 + y / 30 + phase) & 1) == 0 ? 255 : 0 // R
            }
        }
        return pixels
    }

    private func upload(_ pixels: [UInt8]) {
        pixels.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: base, bytesPerRow: width * 4)
        }
    }

    private func viewport(_ w: Int, _ h: Int) -> MTLViewport {
        let scale = min(Double(w) / Double(width), Double(h) / Double(height))
        let fittedWidth = max(1, floor(Double(width) * scale))
        let fittedHeight = max(1, floor(Double(height) * scale))
        return MTLViewport(originX: floor((Double(w) - fittedWidth) / 2),
                           originY: floor((Double(h) - fittedHeight) / 2),
                           width: fittedWidth, height: fittedHeight, znear: 0, zfar: 1)
    }

    private func encode(_ command: MTLCommandBuffer, target: MTLTexture) throws {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw EmulationError.configuration("Metal render encoder unavailable")
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setViewport(viewport(target.width, target.height))
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable, let command = queue.makeCommandBuffer() else { return }
        do {
            try encode(command, target: drawable.texture)
            command.present(drawable)
            command.commit()
            // Synchronous bring-up path: no texture mutation while GPU work is in flight.
            command.waitUntilCompleted()
            guard command.status == .completed else {
                throw EmulationError.configuration("Metal GPU failure: \(String(describing: command.error))")
            }
            frames += 1
            if smokeTest && frames == 3 { stop() }
        } catch {
            failure = String(describing: error)
            stop()
        }
    }

    func windowWillClose(_ notification: Notification) { stop() }

    private func stop() {
        NSApplication.shared.stop(nil)
        // Wake the run loop so stop() also works from a timer or window callback.
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                                         modifierFlags: [], timestamp: 0, windowNumber: 0,
                                         context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApplication.shared.postEvent(event, atStart: true)
        }
    }

    func runWindow(smokeTest: Bool) throws {
        self.smokeTest = smokeTest
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let menu = NSMenu()
        let item = NSMenuItem()
        let applicationMenu = NSMenu()
        applicationMenu.addItem(withTitle: "Quit BeigeBox", action: #selector(NSApplication.stop(_:)), keyEquivalent: "q")
        item.submenu = applicationMenu
        menu.addItem(item)
        app.mainMenu = menu
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 630),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "BeigeBox — HOST VIDEO TEST — not guest output"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 480, height: 360)
        let view = MTKView(frame: .zero, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.preferredFramesPerSecond = 30
        view.delegate = self
        let label = NSTextField(labelWithString: "HOST METAL TEST • No guest framebuffer or OS boot")
        label.alignment = .center
        let content = NSView()
        for child in [view, label] {
            child.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(child)
        }
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            view.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 8),
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        window.contentView = content
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        if smokeTest {
            deadline = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.failure = "Metal window did not complete three frames within ten seconds"
                    self?.stop()
                }
            }
        }
        app.run()
        deadline?.invalidate()
        view.isPaused = true
        window.orderOut(nil)
        if let failure { throw EmulationError.configuration(failure) }
        if smokeTest && frames < 3 { throw EmulationError.configuration("Metal smoke test closed early") }
        print("Metal window: \(frames) completed frames; host diagnostic only.")
    }

    /// Exercise the same shader used by the window, including orientation, channels,
    /// resized targets, letterboxing and a second texture upload. No display required.
    func selfTest() throws {
        for (w, h, phase) in [(320, 240, 0), (640, 480, 1), (800, 480, 2), (320, 320, 3)] {
            let expected = pattern(phase: phase)
            upload(expected)
            let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                                       width: w, height: h, mipmapped: false)
            description.storageMode = .private
            description.usage = .renderTarget
            let rowBytes = (w * 4 + 255) & ~255
            guard let target = device.makeTexture(descriptor: description),
                  let readback = device.makeBuffer(length: rowBytes * h, options: .storageModeShared),
                  let command = queue.makeCommandBuffer() else {
                throw EmulationError.configuration("Metal self-test allocation failed")
            }
            try encode(command, target: target)
            guard let blit = command.makeBlitCommandEncoder() else {
                throw EmulationError.configuration("Metal readback encoder unavailable")
            }
            blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: w, height: h, depth: 1), to: readback, destinationOffset: 0,
                      destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * h)
            blit.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else {
                throw EmulationError.configuration("Metal self-test GPU failure: \(String(describing: command.error))")
            }
            let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
            let rect = viewport(w, h)
            for y in 0..<h {
                for x in 0..<w {
                    let dx = Double(x) - rect.originX, dy = Double(y) - rect.originY
                    let inside = dx >= 0 && dy >= 0 && dx < rect.width && dy < rect.height
                    let sx = Int((dx + 0.5) * Double(width) / rect.width)
                    let sy = Int((dy + 0.5) * Double(height) / rect.height)
                    for channel in 0..<4 {
                        let value: UInt8 = inside ? expected[(sy * width + sx) * 4 + channel] : (channel == 3 ? 255 : 0)
                        guard bytes[y * rowBytes + x * 4 + channel] == value else {
                            throw EmulationError.configuration("Metal pixel mismatch at \(x),\(y), channel \(channel), target \(w)x\(h)")
                        }
                    }
                }
            }
            print("Metal readback PASS: \(w)x\(h), phase \(phase), all BGRA bytes match")
        }
        upload(pattern(phase: 0))
    }
}