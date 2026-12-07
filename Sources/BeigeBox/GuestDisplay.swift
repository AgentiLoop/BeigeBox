import AppKit
import Metal
import MetalKit
import BeigeBoxCore

/// Live guest display: runs the Machine on a background thread and presents
/// the emulated ATI Rage CRTC image in a Metal window (nearest-neighbour,
/// aspect-preserving). Closing the window or Command-Q stops emulation.
///
/// Nothing about the picture is computed on the processor: the window maps the card's
/// video memory as a Metal buffer, and the fragment shader does the colour-table lookup,
/// the 15/16/24/32-bit unpacking and the hardware cursor for each pixel it draws. The
/// emulation thread only publishes `DisplayState` — where the picture is and what the
/// palette and cursor registers say — once a guest frame, and says whether anything was
/// drawn. The window is not animated: it redraws only when that says the picture moved,
/// so a guest sitting at an idle desktop costs the main thread nothing at all.
final class GuestFrame: @unchecked Sendable {
    private let lock = NSLock()
    private var state: DisplayState?
    var status = "starting"
    var stop = false
    /// Set by the emulation thread when the guest switched the machine off; the window then quits.
    var poweredOff = false
    /// Counts keys and mouse movements handed to the guest. The emulation thread watches it:
    /// a guest whose user is doing something is never throttled as idle.
    private var inputs: UInt64 = 0
    /// Signalled when input arrives so that a resting emulation thread wakes at once
    /// instead of at the end of its sleep: that is what lets it rest in long stretches
    /// without the guest feeling slow to a click or a key.
    private let awake = DispatchSemaphore(value: 0)
    /// Set when a published frame differs from the one the window last drew.
    private var changed = true
    /// The window asks to be redrawn through this; set once the view exists.
    var needsDisplay: (() -> Void)?

    func publish(_ s: DisplayState?, drew: Bool) {
        lock.lock()
        let moved = drew || s != state
        state = s
        if moved { changed = true }
        lock.unlock()
        if moved { needsDisplay?() }
    }

    /// The state to draw, and false when nothing has moved since the last call.
    func take() -> (state: DisplayState?, changed: Bool) {
        lock.lock(); defer { changed = false; lock.unlock() }
        return (state, changed)
    }
    func noteInput() { lock.lock(); inputs &+= 1; lock.unlock(); awake.signal() }

    /// Sleep for up to `seconds`, returning as soon as input arrives.
    func rest(upTo seconds: Double) {
        guard seconds > 0 else { return }
        _ = awake.wait(timeout: .now() + seconds)
    }
    var inputCount: UInt64 { lock.lock(); defer { lock.unlock() }; return inputs }
}

@MainActor
final class GuestDisplay: NSObject, MTKViewDelegate, NSWindowDelegate {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    /// The card's video memory, as the GPU sees it: one buffer over the emulation's own
    /// pages, so a frame costs no copy. The guest may write while the GPU reads, which is
    /// what a real card's display does too.
    private let vram: MTLBuffer
    private let shared: GuestFrame
    private var window: NSWindow?
    private var view: GuestView?
    private var shownSize = CGSize.zero
    private var title = ""
    /// Receives host keyboard and mouse input (the machine's CUDA/ADB controller).
    var input: Cuda?

    init(device: MTLDevice, shared: GuestFrame, video: ATIRage) throws {
        self.device = device
        self.shared = shared
        guard let queue = device.makeCommandQueue() else { throw EmulationError.configuration("No Metal command queue") }
        self.queue = queue
        guard let vram = device.makeBuffer(bytesNoCopy: UnsafeMutableRawPointer(video.vram), length: ATIRage.vramSize,
                                           options: .storageModeShared, deallocator: nil) else {
            throw EmulationError.configuration("No Metal buffer over the card's video memory")
        }
        self.vram = vram
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct V { float4 position [[position]]; float2 uv; };
        // The CRTC and cursor registers the emulation publishes once a frame.
        struct Screen {
            uint width, height, depth, start, pitch, dacMask, eightBitDAC;
            uint cursorVisible, cursorBase, cursorLeft, cursorTop, cursorSkipX, cursorSkipY;
            uint cursorColor0, cursorColor1;
        };
        vertex V guestVertex(uint id [[vertex_id]]) {
            float2 p[4] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1) };
            V v; v.position = float4(p[id], 0, 1); v.uv = float2((p[id].x + 1) / 2, (1 - p[id].y) / 2); return v;
        }
        static inline uint load(const device uchar *vram, uint address) {
            return vram[min(address, uint(VRAMSIZE) - 1)];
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
                if (s.depth == 3) c = float3((p >> 10) & 31, (p >> 5) & 31, p & 31) / 31.0;
                else c = float3((p >> 11) & 31, ((p >> 5) & 63) / 2.0, p & 31) / 31.0;
            } else if (s.depth == 5) {                // 24 bits a pixel, blue first
                uint a = row + x * 3;
                c = float3(load(vram, a + 2), load(vram, a + 1), load(vram, a)) / 255.0;
            } else {                                  // 32 bits a pixel, blue first
                uint a = row + x * 4;
                c = float3(load(vram, a + 2), load(vram, a + 1), load(vram, a)) / 255.0;
            }
            // The 64 × 64 cursor: two bits a pixel, 16 bytes a row, leftmost pixel in the
            // low bits. 0 and 1 are its two colours, 2 is transparent, 3 inverts the screen.
            if (s.cursorVisible != 0 && x >= s.cursorLeft && y >= s.cursorTop) {
                uint column = x - s.cursorLeft + s.cursorSkipX, line = y - s.cursorTop + s.cursorSkipY;
                if (column < 64 && line < 64) {
                    uint code = (load(vram, s.cursorBase + line * 16 + column / 4) >> ((column & 3) * 2)) & 3;
                    if (code == 3) c = float3(1.0) - c;
                    else if (code != 2) {
                        uint k = code == 0 ? s.cursorColor0 : s.cursorColor1;
                        c = float3((k >> 24) & 255, (k >> 16) & 255, (k >> 8) & 255) / 255.0;
                    }
                }
            }
            return float4(c, 1.0);
        }
        """.replacingOccurrences(of: "VRAMSIZE", with: "\(ATIRage.vramSize)")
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
        view.onKey = { [weak self] code, down in self?.shared.noteInput(); self?.input?.key(code, down: down) }
        view.onMouse = { [weak self] dx, dy, button in self?.shared.noteInput(); self?.input?.mouse(dx: dx, dy: dy, button: button) }
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        // Not animated: the emulation asks for a redraw when the guest's picture has moved,
        // and a guest that is drawing nothing costs the main thread nothing. At most one
        // redraw is outstanding, so a busy guest still draws at the display's own rate.
        view.isPaused = true
        view.enableSetNeedsDisplay = true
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
        shared.needsDisplay = { [weak view] in
            DispatchQueue.main.async { view?.needsDisplay = true }
        }
        // The guest's shut-down and the status in the title still have to be noticed while
        // nothing is being drawn; four times a second is enough for both.
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        app.activate(ignoringOtherApps: true)
        app.run()
    }

    /// Off the drawing path: quit when the guest switched the machine off, and keep the
    /// window's title up to date with what the emulation thread reports.
    private func tick() {
        if shared.poweredOff {
            view?.releaseInput()
            NSApplication.shared.terminate(nil)
            return
        }
        let hint = view?.captured == true ? "Esc releases the mouse" : "click to capture mouse"
        let title = "BeigeBox — Power Macintosh G3 — \(shared.status) — \(hint)"
        if title != self.title { self.title = title; window?.title = title }
    }

    func windowDidResignKey(_ notification: Notification) { view?.releaseInput() }

    func windowWillClose(_ notification: Notification) {
        view?.releaseInput()
        shared.stop = true
        NSApplication.shared.terminate(nil)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { view.needsDisplay = true }

    /// Draw one host frame: hand the GPU the card's video memory, the CRTC registers and
    /// the colour table. The processor touches no pixels here.
    func draw(in view: MTKView) {
        guard let state = shared.take().state, state.width > 0,
              let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor,
              let command = queue.makeCommandBuffer() else { return }
        let size = CGSize(width: state.width, height: state.height)
        if size != shownSize { shownSize = size; self.view?.guestSize = size; takeShape(of: size) }
        var screen = [UInt32(state.width), UInt32(state.height), UInt32(state.depth), UInt32(state.start),
                      UInt32(state.pitch), UInt32(state.dacMask), state.eightBitDAC ? 1 : 0,
                      state.cursorVisible ? 1 : 0, UInt32(state.cursorBase), UInt32(state.cursorLeft),
                      UInt32(state.cursorTop), UInt32(state.cursorSkipX), UInt32(state.cursorSkipY),
                      state.cursorColor0, state.cursorColor1]
        if let encoder = command.makeRenderCommandEncoder(descriptor: pass) {
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentBuffer(vram, offset: 0, index: 0)
            encoder.setFragmentBytes(&screen, length: screen.count * 4, index: 1)
            encoder.setFragmentBytes(state.palette, length: state.palette.count, index: 2)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()
        }
        command.present(drawable)
        command.commit()
    }

    /// Give the window the shape of a guest screen the picture is stretched over: its
    /// aspect ratio (640×480 and 1600×1200 are 4:3, 1280×1024 is 5:4) and a size that
    /// still fits on the host screen, so that a change to 1600×1200 is not shown squashed.
    private func takeShape(of guest: CGSize) {
        guard let window else { return }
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
