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
    /// Set by the emulation thread when the guest switched the machine off; the window then quits.
    var poweredOff = false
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
    private var view: GuestView?
    /// Receives host keyboard and mouse input (the machine's CUDA/ADB controller).
    var input: Cuda?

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
        let view = GuestView(frame: window.contentView!.bounds, device: device)
        view.onKey = { [weak self] code, down in self?.input?.key(code, down: down) }
        view.onMouse = { [weak self] dx, dy, button in self?.input?.mouse(dx: dx, dy: dy, button: button) }
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.preferredFramesPerSecond = 30
        view.delegate = self
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        window.delegate = self
        window.acceptsMouseMovedEvents = true
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        self.window = window
        self.view = view
        app.activate(ignoringOtherApps: true)
        app.run()
    }

    func windowDidResignKey(_ notification: Notification) { view?.releaseInput() }

    func windowWillClose(_ notification: Notification) {
        view?.releaseInput()
        shared.stop = true
        NSApplication.shared.terminate(nil)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        if shared.poweredOff { // the guest's Shut Down switches the machine off: nothing left to show
            self.view?.releaseInput()
            NSApplication.shared.terminate(nil)
            return
        }
        let hint = self.view?.captured == true ? "Esc releases the mouse" : "click to capture mouse"
        window?.title = "BeigeBox — Power Macintosh G3 — \(shared.status) — \(hint)"
        guard let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor,
              let command = queue.makeCommandBuffer() else { return }
        if let frame = shared.latest() {
            self.view?.guestSize = CGSize(width: frame.width, height: frame.height)
            if texture?.width != frame.width || texture?.height != frame.height {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: frame.width,
                                                                 height: frame.height, mipmapped: false)
                texture = device.makeTexture(descriptor: d)
                takeShape(of: frame)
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

    /// Give the window the shape of a guest screen the picture is stretched over: its
    /// aspect ratio (640×480 and 1600×1200 are 4:3, 1280×1024 is 5:4) and a size that
    /// still fits on the host screen, so that a change to 1600×1200 is not shown squashed.
    private func takeShape(of frame: (width: Int, height: Int, pixels: [UInt8])) {
        guard let window else { return }
        let guest = NSSize(width: frame.width, height: frame.height)
        window.contentAspectRatio = guest
        let room = window.screen?.visibleFrame.size ?? guest
        let scale = min(1, min(room.width / guest.width, room.height / guest.height))
        window.setContentSize(NSSize(width: guest.width * scale, height: guest.height * scale))
    }
}

/// The guest's screen, keyboard and mouse. A click captures the pointer, which then
/// moves the guest's; Escape releases it to the host Mac. Keys go to the guest while
/// the view has the focus.
final class GuestView: MTKView {
    var onKey: ((UInt8, Bool) -> Void)?
    var onMouse: ((Int, Int, Bool) -> Void)?
    var guestSize = CGSize(width: 640, height: 480)
    private(set) var captured = false
    private var buttonDown = false
    private var remainder = NSPoint.zero
    private var modifiers: NSEvent.ModifierFlags = []
    private var held: Set<UInt8> = []
    private var tracking: NSTrackingArea?
    private var commandKeyUps: Any?
    private static let modifierKeys: [(NSEvent.ModifierFlags, UInt8)] = [
        (.command, 0x37), (.shift, 0x38), (.capsLock, 0x39), (.option, 0x3A), (.control, 0x36)]

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow,
            .inVisibleRect, .enabledDuringMouseDrag], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    /// macOS virtual key codes are the ADB key codes, except for the arrow keys.
    private func guestKey(_ code: UInt16) -> UInt8? {
        switch code {
        case 123...126: return UInt8(code - 64) // left, right, down, up = 0x3B...0x3E
        case 0...53, 65...92, 96...122: return UInt8(code)
        default: return nil
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 && captured { releaseInput(); return }
        if !event.isARepeat, let code = guestKey(event.keyCode), held.insert(code).inserted { onKey?(code, true) }
    }

    override func keyUp(with event: NSEvent) {
        if let code = guestKey(event.keyCode), held.remove(code) != nil { onKey?(code, false) }
    }

    /// AppKit does not dispatch a key's release while Command is down, so the guest
    /// would keep the letter of every Command shortcut held. This hears those releases.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let commandKeyUps { NSEvent.removeMonitor(commandKeyUps) }
        commandKeyUps = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            MainActor.assumeIsolated {
                if let self, event.modifierFlags.contains(.command), let window = self.window,
                   (event.window ?? NSApp.keyWindow) === window, window.firstResponder === self {
                    self.keyUp(with: event)
                }
            }
            return event
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Command-Q remains the host's Quit shortcut; every other Command key goes to the guest.
        guard event.modifierFlags.contains(.command), event.keyCode != 12,
              window?.firstResponder === self else { return false }
        keyDown(with: event)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        for (flag, code) in Self.modifierKeys where modifiers.contains(flag) != event.modifierFlags.contains(flag) {
            onKey?(code, event.modifierFlags.contains(flag))
        }
        modifiers = event.modifierFlags
    }

    private func moveMouse(_ event: NSEvent) {
        guard captured, bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(bounds.width / guestSize.width, bounds.height / guestSize.height)
        remainder.x += event.deltaX / scale
        remainder.y += event.deltaY / scale
        let dx = Int(remainder.x), dy = Int(remainder.y)
        remainder.x -= CGFloat(dx)
        remainder.y -= CGFloat(dy)
        if dx != 0 || dy != 0 { onMouse?(dx, dy, buttonDown) }
    }

    override func mouseMoved(with event: NSEvent) { moveMouse(event) }
    override func mouseDragged(with event: NSEvent) { moveMouse(event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if !captured {
            guard window?.isKeyWindow == true, CGAssociateMouseAndMouseCursorPosition(0) == .success else { return }
            captured = true
            remainder = .zero
            NSCursor.hide()
            flagsChanged(with: event)
            return // The capturing click is not sent to the guest.
        }
        buttonDown = true
        onMouse?(0, 0, true)
    }

    override func mouseUp(with event: NSEvent) {
        guard buttonDown else { return }
        buttonDown = false
        onMouse?(0, 0, false)
    }

    /// Give the pointer back to the host and release everything the guest holds down.
    func releaseInput() {
        if captured {
            captured = false
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
        }
        if buttonDown { buttonDown = false; onMouse?(0, 0, false) }
        for code in held { onKey?(code, false) }
        held = []
        for (flag, code) in Self.modifierKeys where modifiers.contains(flag) { onKey?(code, false) }
        modifiers = []
    }
}
