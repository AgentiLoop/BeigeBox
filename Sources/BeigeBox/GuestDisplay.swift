import AppKit
import Metal
import MetalKit
import BeigeBoxCore

/// Live guest display: runs the Machine on a background thread and presents
/// the emulated ATI Rage CRTC image in a Metal window (nearest-neighbour,
/// aspect-preserving). Closing the window or Command-Q with input released stops emulation.
///
/// The picture is unpacked on the GPU: the fragment shader does the colour-table lookup,
/// the 15/16/24/32-bit unpacking and the hardware cursor for each pixel it draws. What it
/// draws from is a captured frame, never the card's live video memory: the emulation thread
/// publishes `DisplayState` — where the picture is and what the palette and cursor
/// registers say — and copies the picture's bytes into a buffer the GPU owns
/// (`MetalScanout.capture`). It does so when the guest has finished drawing, not at a
/// moment of the display's choosing (`FrameHold`, in the emulation loop), so the window
/// does not show a redraw half done. The guest goes on writing video memory while the
/// window draws the copy. The main thread converts and copies no pixels; it only encodes
/// the draw. The window is not animated: it redraws only when a new frame was captured, so
/// a guest sitting at an idle desktop costs the main thread nothing at all.
final class GuestFrame: @unchecked Sendable {
    private let lock = NSLock()
    private var state: DisplayState?
    private var statusText = "starting"
    var status: String {
        get { lock.lock(); defer { lock.unlock() }; return statusText }
        set { lock.lock(); statusText = newValue; lock.unlock() }
    }
    var hasVideo: Bool { lock.lock(); defer { lock.unlock() }; return state != nil }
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
    /// Copies the guest's picture into a frame for the window, and says whether it could
    /// (`MetalScanout.capture`). The window sets it after the emulation thread has started.
    private var capture: (@Sendable (DisplayState) -> Bool)?
    /// Emulation thread only: a picture that moved has still to be captured.
    private var uncaptured = false
    /// Emulation thread only: how many pictures were captured for the window.
    private(set) var captured: UInt64 = 0

    func captures(with capture: @escaping @Sendable (DisplayState) -> Bool) {
        lock.lock(); self.capture = capture; lock.unlock()
    }

    /// Emulation thread. A picture that moved is captured here, between the guest's
    /// writes, before the window is told of it; one that could not be captured (no window
    /// yet, or every frame still with the GPU) is tried again at the next call. The caller
    /// chooses the moment: it does not call while the guest is in the middle of a redraw.
    func publish(_ s: DisplayState?, drew: Bool) {
        lock.lock()
        let moved = drew || uncaptured || s != state
        let capture = self.capture
        lock.unlock()
        guard moved else { return }
        if let s {
            uncaptured = capture?(s) != true
            if uncaptured { return }
            captured &+= 1
        }
        lock.lock()
        state = s
        changed = true
        lock.unlock()
        needsDisplay?()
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
    /// The card's scanout on the GPU (BeigeBoxCore/MetalScanout.swift): the same pipeline
    /// `--screenshot` and the tests draw with, encoding straight into this window's drawable.
    private let scanout: MetalScanout
    private let shared: GuestFrame
    private var window: NSWindow?
    private var view: GuestView?
    private var shownSize = CGSize.zero
    private var title = ""
    private var diagnostic: NSTextField?
    /// Receives host keyboard and mouse input (the machine's CUDA/ADB controller).
    var input: Cuda?

    init(device: MTLDevice, shared: GuestFrame, video: ATIRage) throws {
        self.device = device
        self.shared = shared
        let scanout = try MetalScanout(device: device, video: video)
        self.scanout = scanout
        super.init()
        shared.captures { scanout.capture($0) }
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
        view.onMouse = { [weak self] dx, dy, buttons in self?.shared.noteInput(); self?.input?.mouse(dx: dx, dy: dy, buttons: buttons) }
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
        let diagnostic = NSTextField(wrappingLabelWithString: "")
        diagnostic.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        diagnostic.textColor = .white
        diagnostic.backgroundColor = NSColor(white: 0.12, alpha: 1)
        diagnostic.drawsBackground = true
        diagnostic.isSelectable = true
        diagnostic.isHidden = true
        diagnostic.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(diagnostic)
        NSLayoutConstraint.activate([
            diagnostic.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            diagnostic.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            diagnostic.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        self.diagnostic = diagnostic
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
        let status = shared.status
        let stopped = status.hasPrefix("STOP:")
        let hasVideo = shared.hasVideo
        diagnostic?.isHidden = hasVideo && !stopped
        if !hasVideo || stopped {
            diagnostic?.stringValue = "BeigeBox — host diagnostics (not guest video)\n\n"
                + (hasVideo ? "Emulation halted.\n\n" : "Guest video is unavailable.\n\n")
                + status
                + (stopped ? "\n\nEmulation has stopped; this is not a successful reboot."
                           : "\n\nWaiting for the guest to enable its display.")
            if stopped, view?.captured == true { view?.releaseInput() }
        }
        let hint = view?.captured == true ? "Esc releases the mouse" : "click to capture mouse"
        let title = "BeigeBox — Power Macintosh G3 — \(status.components(separatedBy: "\n").first ?? status) — \(hint)"
        if title != self.title { self.title = title; window?.title = title }
    }

    func windowDidResignKey(_ notification: Notification) { view?.releaseInput() }

    func windowWillClose(_ notification: Notification) {
        view?.releaseInput()
        shared.stop = true
        NSApplication.shared.terminate(nil)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { view.needsDisplay = true }

    /// Draw one host frame: hand the GPU the frame last captured, with the CRTC registers
    /// and the colour table it was captured with. The processor touches no pixels here.
    func draw(in view: MTKView) {
        let enabled = shared.take().state != nil
        guard let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor,
              let command = scanout.queue.makeCommandBuffer() else { return }
        if enabled, let state = scanout.encodeCaptured(pass: pass, command: command,
                                                       width: drawable.texture.width, height: drawable.texture.height) {
            let size = CGSize(width: state.width, height: state.height)
            if size != shownSize { shownSize = size; self.view?.guestSize = size; takeShape(of: size) }
        } else {
            // A disabled CRTC still needs a presented frame: returning here retains the
            // previous desktop throughout reset, until the ROM enables video again.
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = view.clearColor
            guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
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
    /// Movement, and the buttons held: bit 0 the left button, bit 1 the right.
    var onMouse: ((Int, Int, UInt8) -> Void)?
    var guestSize = CGSize(width: 640, height: 480)
    private(set) var captured = false
    private var buttonsDown: UInt8 = 0
    private var remainder = NSPoint.zero
    private var modifiers: NSEvent.ModifierFlags = []
    private var held: Set<UInt8> = []
    private var tracking: NSTrackingArea?
    private var keyboardMonitor: Any?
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

    /// Captured keys bypass host menu shortcuts, including Command-Q. Also hear
    /// Command-key releases that AppKit does not deliver to the first responder.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor) }
        keyboardMonitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self, let window = self.window, window.isKeyWindow,
                      (event.window ?? NSApp.keyWindow) === window, window.firstResponder === self else { return false }
                if self.captured {
                    switch event.type {
                    case .keyDown: self.keyDown(with: event)
                    case .keyUp: self.keyUp(with: event)
                    case .flagsChanged: self.flagsChanged(with: event)
                    default: break
                    }
                    return true
                }
                if event.type == .keyUp && event.modifierFlags.contains(.command) {
                    self.keyUp(with: event)
                }
                return false
            }
            return consumed ? nil : event
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Command-Q quits the host only after capture has been released.
        guard event.modifierFlags.contains(.command), captured || event.keyCode != 12,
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
        if dx != 0 || dy != 0 { onMouse?(dx, dy, buttonsDown) }
    }

    override func mouseMoved(with event: NSEvent) { moveMouse(event) }
    override func mouseDragged(with event: NSEvent) { moveMouse(event) }
    override func rightMouseDragged(with event: NSEvent) { moveMouse(event) }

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
        press(1)
    }

    override func mouseUp(with event: NSEvent) { release(1) }

    /// The right button goes to the guest once the pointer is captured; it does not capture.
    override func rightMouseDown(with event: NSEvent) { if captured { press(2) } }
    override func rightMouseUp(with event: NSEvent) { release(2) }

    private func press(_ button: UInt8) {
        buttonsDown |= button
        onMouse?(0, 0, buttonsDown)
    }

    private func release(_ button: UInt8) {
        guard buttonsDown & button != 0 else { return }
        buttonsDown &= ~button
        onMouse?(0, 0, buttonsDown)
    }

    /// Give the pointer back to the host and release everything the guest holds down.
    func releaseInput() {
        if captured {
            captured = false
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
        }
        if buttonsDown != 0 { buttonsDown = 0; onMouse?(0, 0, 0) }
        for code in held { onKey?(code, false) }
        held = []
        for (flag, code) in Self.modifierKeys where modifiers.contains(flag) { onKey?(code, false) }
        modifiers = []
    }
}
