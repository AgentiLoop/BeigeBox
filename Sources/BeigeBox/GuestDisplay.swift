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
/// the draw. The window checks for a new frame on each refresh of the host display, at 60
/// a second, and draws only when one was captured, so a guest sitting at an idle desktop
/// costs the main thread next to nothing.
final class GuestFrame: @unchecked Sendable {
    private let lock = NSCondition()
    struct CDRequest: Sendable {
        var image: String?
        var physical: String?
        var scsi: Bool
        var channel: Int
    }
    private var cdRequest: CDRequest?
    private var cdResult: (CDRequest, String?)?

    func requestCD(_ request: CDRequest) {
        lock.lock(); cdRequest = request; inputs &+= 1; lock.signal(); lock.unlock()
    }

    /// Only the emulation thread opens and changes a disc, between execution slices.
    func processCD(on machine: Machine) {
        lock.lock(); let request = cdRequest; cdRequest = nil; lock.unlock()
        guard let request else { return }
        var failure: String?
        do {
            let media: (any OpticalMedia)?
            if let path = request.physical { media = try PhysicalOpticalMedia(path: path) }
            else if let path = request.image { media = try BlockImage(url: URL(fileURLWithPath: path), readOnly: true) }
            else { media = nil }
            if request.scsi { try machine.heathrow.mesh.replaceCDMedia(media) }
            else { try machine.heathrow.ide[request.channel].replaceCDMedia(media) }
        } catch { failure = String(describing: error) }
        lock.lock(); cdResult = (request, failure); lock.unlock()
    }

    func takeCDResult() -> (CDRequest, String?)? {
        lock.lock(); defer { cdResult = nil; lock.unlock() }; return cdResult
    }
    private var state: DisplayState?
    private var statusText = "starting"
    var status: String {
        get { lock.lock(); defer { lock.unlock() }; return statusText }
        set { lock.lock(); statusText = newValue; lock.unlock() }
    }
    var hasVideo: Bool { lock.lock(); defer { lock.unlock() }; return state != nil }
    var stop = false
    /// Set by Pause in the window: the emulation thread runs nothing until it is cleared.
    var paused = false
    /// Set by Reset in the window; the emulation thread resets the machine and clears it.
    var resetWanted = false
    /// Set by the emulation thread when it has stopped and written back the disk and NVRAM.
    var finished = false
    /// Set by the emulation thread when the guest switched the machine off; the window stays blank.
    var poweredOff = false
    /// Counts keys and mouse movements handed to the guest. The emulation thread watches it:
    /// a guest whose user is doing something is never throttled as idle.
    private var inputs: UInt64 = 0
    /// Set when a published frame differs from the one the window last drew.
    private var changed = true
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
    }

    /// The state to draw, and false when nothing has moved since the last call.
    func take() -> (state: DisplayState?, changed: Bool) {
        lock.lock(); defer { changed = false; lock.unlock() }
        return (state, changed)
    }
    func noteInput() { lock.lock(); inputs &+= 1; lock.signal(); lock.unlock() }

    /// Sleep for up to `seconds`, returning as soon as input arrives.
    func rest(upTo seconds: Double, unlessInputChangedSince expected: UInt64? = nil) {
        guard seconds > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        let observed = expected ?? inputs
        let until = Date(timeIntervalSinceNow: seconds)
        while inputs == observed {
            if !lock.wait(until: until) { break }
        }
    }
    var inputCount: UInt64 { lock.lock(); defer { lock.unlock() }; return inputs }
}

@MainActor
final class GuestDisplay: NSObject, MTKViewDelegate, NSWindowDelegate {
    private let device: MTLDevice
    /// The card's scanout on the GPU (BeigeBoxCore/MetalScanout.swift): the same pipeline
    /// `--screenshot` and the tests draw with, encoding straight into this window's drawable.
    /// Start replaces it and `shared` with the next machine's.
    private var scanout: MetalScanout
    private var shared: GuestFrame
    private var window: NSWindow?
    private var view: GuestView?
    private var shownSize = CGSize.zero
    private var title = ""
    private var diagnostic: NSTextField?
    /// The guest has shown a picture this run: losing it later is the guest turning its
    /// display off (Energy Saver display sleep), which guest mouse or key input wakes.
    private var hadVideo = false
    /// Receives host keyboard and mouse input (the machine's CUDA/ADB controller).
    var input: Cuda?
    /// The options this run started with, and the ones the menus and toolbar have chosen
    /// since; the second take effect at Start.
    private var startedWith: LaunchSettings
    private var changingCD = false
    private lazy var mediaPatches = MediaPatchesMenu(
        releaseInput: { [weak self] in self?.view?.releaseInput() },
        attach: { [weak self] url in self?.changeCD(image: url.path, physical: nil) },
        useForStart: { [weak self] url, launch in
            self?.change {
                $0.cdrom = url.path; $0.physicalCD = nil
                for key in ["--boot-device", "--boot-file", "--boot-command"] { $0.other[key] = nil }
                $0.apply(launch: launch)
            }
        })
    private var settings: LaunchSettings
    private var toolbarItems: [NSToolbarItem.Identifier: NSToolbarItem] = [:]
    private var statusLabel: NSTextField?
    private var hintLabel: NSTextField?
    private var starting = false
    /// Machine ▸ My Machines ▸ Manage Machines….
    private let machineManager = MachineManager()
    /// The app's window before the first Start: no machine runs behind it.
    private var idle: Bool
    private let traceFrames = ProcessInfo.processInfo.environment["BEIGEBOX_FRAME_TRACE"] == "1"
    /// The next refresh draws even without a new picture: the window changed size, or the
    /// machine was switched off.
    private var redrawWanted = true

    init(device: MTLDevice, shared: GuestFrame, video: ATIRage, settings: LaunchSettings, idle: Bool = false, machine: Machine? = nil) throws {
        self.idle = idle
        self.device = device
        self.shared = shared
        self.startedWith = settings
        self.settings = settings
        let scanout = try Self.scanout(device: device, video: video, machine: machine)
        self.scanout = scanout
        super.init()
        Self.capture(into: shared, with: scanout, trace: traceFrames)
    }

    private static func scanout(device: MTLDevice, video: ATIRage, machine: Machine?) throws -> MetalScanout {
        // A Radeon's pictures are captured by the GPU, in order with its Metal drawing.
        if let machine, machine.displayCard == .radeon7000 || machine.displayCard == .radeon7000AGP,
           let radeon = machine.radeon7000 {
            return try MetalScanout(device: device, radeon: radeon)
        }
        let memory = machine?.displayMemory ?? (pointer: video.vram, size: ATIRage.vramSize)
        return try MetalScanout(device: device, vram: memory.pointer, size: memory.size)
    }

    private static func capture(into shared: GuestFrame, with scanout: MetalScanout, trace traceFrames: Bool) {
        shared.captures { state in
            let start = traceFrames ? ProcessInfo.processInfo.systemUptime : 0
            let captured = scanout.capture(state)
            if traceFrames {
                print(String(format: "VIDEO capture host=%.6f duration_ms=%.3f success=%d",
                             start, (ProcessInfo.processInfo.systemUptime - start) * 1000, captured ? 1 : 0))
            }
            return captured
        }
    }

    /// Host keys and mouse to whichever machine is running in the window.
    private func connectInput(_ view: GuestView) {
        view.onKey = { [weak self] code, down in self?.shared.noteInput(); self?.input?.key(code, down: down) }
        view.onMouse = { [weak self] dx, dy, buttons in
            guard let self else { return }
            shared.noteInput()
            input?.point(dx: dx, dy: dy, buttons: buttons)
            // A display the guest put to sleep wakes only for a brisk movement (Cuda.nudge).
            if hadVideo, !shared.hasVideo, dx != 0 || dy != 0 { input?.nudge() }
        }
    }


    func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        buildMenus()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "BeigeBox — Power Macintosh G3"
        let toolbar = NSToolbar(identifier: "BeigeBox")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        window.titleVisibility = .hidden
        window.contentAspectRatio = NSSize(width: 4, height: 3)
        let view = GuestView(frame: window.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 640, height: 480), device: device)
        connectInput(view)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        // Driven by the host display's refresh at 60 frames a second (every refresh of a
        // 60 Hz screen, every other one of a 120 Hz screen), so pictures reach the screen
        // evenly. A refresh with no new picture draws nothing (draw(in:)), so a guest that
        // is drawing nothing costs the main thread next to nothing.
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = 60
        view.delegate = self
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        let diagnostic = PassThroughLabel(wrappingLabelWithString: "")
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

        // The guest's shut-down and the status in the title still have to be noticed while
        // nothing is being drawn; four times a second is enough for both.
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        app.activate(ignoringOtherApps: true)
        app.run()
    }

    /// Off the drawing path: keep the powered-off window blank and its controls available.
    private func tick() {
        if let (request, failure) = shared.takeCDResult() {
            changingCD = false
            if let failure {
                let alert = NSAlert()
                alert.messageText = "Could not change CD/DVD"
                alert.informativeText = failure
                alert.runModal()
            } else {
                startedWith.cdrom = request.image; startedWith.physicalCD = request.physical
                change { $0.cdrom = request.image; $0.physicalCD = request.physical }
            }
        }
        if shared.poweredOff {
            view?.releaseInput()
            input = nil
            if view?.onMouse != nil {
                view?.onMouse = nil
                view?.onKey = nil
                redrawWanted = true
            }
            diagnostic?.isHidden = true
            window?.title = "BeigeBox — Powered Off"
        } else if idle {
            diagnostic?.isHidden = false
            diagnostic?.stringValue = "BeigeBox — Beige Power Macintosh G3\n\n"
                + (settings.rom.map { "ROM: \(URL(fileURLWithPath: $0).lastPathComponent)" } ?? "Choose a ROM")
                + "\nHard disk: " + (settings.disk.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "none")
                + "\nCD-ROM: " + (settings.cdName ?? "none")
                + "\nNVRAM: " + (settings.nvram.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "none (starts empty)")
                + "\n\nChoose the ROM, disks and settings in the toolbar or the Machine, Drives, Boot, View and Debug menus, then click Start."
            if window?.title != "BeigeBox" { window?.title = "BeigeBox" }
            refreshToolbar()
            if starting { startHere() }
            return
        } else {
            let status = shared.status
            let stopped = status.hasPrefix("STOP:")
            let hasVideo = shared.hasVideo
            if hasVideo { hadVideo = true }
            diagnostic?.isHidden = hasVideo && !stopped
            // Only a stop report is selectable (to copy it); otherwise a click anywhere,
            // including on this text, reaches the view and captures the mouse.
            diagnostic?.isSelectable = stopped
            if !hasVideo || stopped {
                let asleep = hadVideo && !stopped
                diagnostic?.stringValue = "BeigeBox — host diagnostics (not guest video)\n\n"
                    + (hasVideo ? "Emulation halted.\n\n" : asleep ? "The guest has turned its display off (display sleep).\n\n" : "Guest video is unavailable.\n\n")
                    + status
                    + (stopped ? "\n\nEmulation has stopped; this is not a successful reboot."
                       : asleep ? "\n\nClick here to capture the mouse, then move it or press a key to wake the display."
                               : "\n\nWaiting for the guest to enable its display.")
                if stopped, view?.captured == true { view?.releaseInput() }
            }
            let hint = view?.captured == true ? "Esc releases the mouse" : "click to capture mouse"
            let title = "BeigeBox — Power Macintosh G3 — \(status.components(separatedBy: "\n").first ?? status) — \(hint)"
            if title != self.title { self.title = title; window?.title = title }
        }
        refreshToolbar()
        if starting, shared.finished { startHere() }
    }

    /// Start, once the last machine has stopped and written back its disk and NVRAM: the
    /// next one runs in this window, in this process.
    private func startHere() {
        starting = false
        settings.applyEnvironment()
        do {
            try BeigeBoxCommand.run(settings.arguments, in: self)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not start BeigeBox"
            alert.informativeText = "\(error)\n\nCheck the ROM and drive settings, then try Start again."
            alert.runModal()
        }
        refreshToolbar()
    }

    /// A machine `BeigeBoxCommand.run` has just started, shown in this window from now on.
    func begin(shared: GuestFrame, machine: Machine, settings started: LaunchSettings) throws {
        let scanout = try Self.scanout(device: device, video: machine.video, machine: machine)
        Self.capture(into: shared, with: scanout, trace: traceFrames)
        self.scanout = scanout
        self.shared = shared
        input = machine.cuda
        idle = false
        startedWith = started
        settings = started
        hadVideo = false
        shownSize = .zero
        redrawWanted = true
        if let view { connectInput(view) }
        diagnostic?.isHidden = true
    }

    func windowDidResignKey(_ notification: Notification) { view?.releaseInput() }

    func windowWillClose(_ notification: Notification) {
        view?.releaseInput()
        shared.stop = true
        NSApplication.shared.terminate(nil)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { redrawWanted = true }

    /// Draw one host frame: hand the GPU the frame last captured, with the CRTC registers
    /// and the colour table it was captured with. The processor touches no pixels here.
    /// Called on every refresh of the host display (at most 60 a second); one with no new
    /// picture and nothing else to redraw returns at once, keeping what is on screen.
    func draw(in view: MTKView) {
        let start = traceFrames ? ProcessInfo.processInfo.systemUptime : 0
        let taken = shared.take()
        guard taken.changed || redrawWanted else { return }
        redrawWanted = false
        let enabled = taken.state != nil && !shared.poweredOff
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
        if traceFrames {
            let submitted = ProcessInfo.processInfo.systemUptime
            print(String(format: "VIDEO draw host=%.6f encode_ms=%.3f", start, (submitted - start) * 1000))
            drawable.addPresentedHandler { presented in
                print(String(format: "VIDEO presented draw_host=%.6f presented_host=%.6f submit_to_present_ms=%.3f",
                             start, presented.presentedTime, (presented.presentedTime - submitted) * 1000))
            }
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
        guard onKey != nil, event.modifierFlags.contains(.command), captured || event.keyCode != 12,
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

    /// Host motion in Mac points becomes guest pixels at the window's scale, as ../MacXT does.
    private func moveMouse(_ event: NSEvent) {
        guard captured, bounds.width > 0, bounds.height > 0, guestSize.width > 0, guestSize.height > 0 else { return }
        let ratio = min(bounds.width / guestSize.width, bounds.height / guestSize.height)
        remainder.x += event.deltaX / ratio
        remainder.y += event.deltaY / ratio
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
            guard onMouse != nil, window?.isKeyWindow == true, CGAssociateMouseAndMouseCursorPosition(0) == .success else { return }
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

// MARK: - Menus and toolbar

// The Machine, Drives, Boot, View, Debug and Window menus and the toolbar over the guest's screen, laid out as
// ../MacXT's (MacXTApp.swift: MenuCommands, DriveItems, EmulatorView's toolbar), with
// BeigeBox's options in place of the NeXT machine's. What a run is started with — ROM,
// memory, drives, processor speed — applies at the next Start, which starts BeigeBox again
// with those options; Pause and Reset act on the running machine.
private extension NSToolbarItem.Identifier {
    static let rom = Self("rom"), disk = Self("disk"), cd = Self("cd"), start = Self("start")
    static let pause = Self("pause"), reset = Self("reset"), status = Self("status"), hint = Self("hint")
    static let speed = Self("speed"), jit = Self("jit"), display = Self("display"), usb = Self("usb")
}

extension GuestDisplay: NSToolbarDelegate, NSMenuItemValidation, NSMenuDelegate {
    private static let nextStart = "Applies on Next Start (Not Reset)"
    private static let windowScales = [50, 100, 150, 200]
    private static let blankDisks = [("512 MB", 512), ("1 GB", 1024), ("2 GB", 2048), ("4 GB", 4096), ("8 GB", 8192)]

    private func item(_ title: String, _ action: Selector?, tag: Int = 0, value: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.tag = tag
        item.representedObject = value
        return item
    }

    private func submenu(_ title: String, _ items: [NSMenuItem], delegate: Bool = false) -> NSMenuItem {
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        if delegate { menu.delegate = self }
        holder.submenu = menu
        return holder
    }

    private static func speedLabel(_ speed: String) -> String {
        switch speed {
        case "1": "1× (33.41 million instructions a second)"
        case "4.5": "4.5× (Mac OS X Server)"
        default: "\(speed)×"
        }
    }

    func buildMenus() {
        // No window tabs, so AppKit adds no tab items to the View and Window menus.
        NSWindow.allowsAutomaticWindowTabbing = false
        let main = NSMenu()
        func top(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = menu
            main.addItem(holder)
            return menu
        }
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        _ = top("BeigeBox", [
            NSMenuItem(title: "About BeigeBox", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""),
            .separator(),
            NSMenuItem(title: "Hide BeigeBox", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"),
            hideOthers,
            NSMenuItem(title: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""),
            .separator(),
            NSMenuItem(title: "Quit BeigeBox", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")])
        _ = top("Machine", [
            item("Start", #selector(start)),
            item("Pause", #selector(togglePause)),
            item("Reset", #selector(reset)),
            .separator(),
            item(Self.nextStart, nil),
            submenu("Presets", LaunchSettings.presets.indices.map {
                item(LaunchSettings.presets[$0].title, #selector(applyPreset(_:)), tag: $0)
            }),
            submenu("My Machines", [], delegate: true),
            item("ROM…", #selector(chooseROM)),
            submenu("Memory", LaunchSettings.memorySizes.map { item("\($0) MB", #selector(setMemory(_:)), tag: $0) }),
            speedMenu(),
            submenu("Processors", (1...4).map { item($0 == 1 ? "1 (Beige G3)" : "\($0)", #selector(setProcessors(_:)), tag: $0) }),
            submenu("Turbo (Next Start)", LaunchSettings.turboModes.map {
                item("\($0.1) (\($0.0))", #selector(setTurbo(_:)), tag: $0.0)
            }),
            item("JIT Compiler (PowerPC → ARM64)", #selector(toggleJIT)),
            item("Host Routines", #selector(toggleHostRoutines)),
            submenu("Network", networkItems()),
            .separator(),
            item("NVRAM File…", #selector(chooseNVRAM)),
            item("New NVRAM File…", #selector(newNVRAM)),
            item("No NVRAM File", #selector(removeNVRAM)),
            .separator(),
            item("Command-Line Options…", #selector(editCommandLine))])
        _ = top("Drives", [item(Self.nextStart, nil),
                           item("Hard Disk Image…", #selector(chooseDisk)),
                           item("New Blank Hard Disk Image…", #selector(newDisk)),
                           item("No Hard Disk", #selector(removeDisk)),
                           submenu("Hard Disk Unit", [item("IDE Master (Unit 0)", #selector(setDiskUnit(_:)), value: "0"),
                                                      item("IDE Slave (Unit 1)", #selector(setDiskUnit(_:)), value: "1")]),
                           .separator()] + cdItems() + [
                           submenu("CD/DVD Connection (Next Start)", [item("IDE Channel 1 Master", #selector(setCDBus(_:)), value: "1"),
                                                         item("IDE Channel 0 Master", #selector(setCDBus(_:)), value: "0"),
                                                         item("SCSI ID 3 (MESH)", #selector(setCDBus(_:)), value: "scsi")]),
                           .separator()] + usbItems())
        main.addItem(mediaPatches.makeMenu())
        _ = top("Boot", [item(Self.nextStart, nil),
                         item("Boot as NVRAM Says", #selector(bootDefault)),
                         item("Open Firmware Boot Device…", #selector(chooseBootDevice)),
                         submenu("Verbose Boot", [
                             item("Default (Keep Boot Arguments)", #selector(setVerboseBoot(_:)), value: ""),
                             item("On", #selector(setVerboseBoot(_:)), value: "on"),
                             item("Off", #selector(setVerboseBoot(_:)), value: "off")]),
                         .separator(),
                         submenu("Direct Boot (Skip the ROM's Firmware)", [
                             item("Off", #selector(setDirectBoot(_:)), value: ""),
                             item("Flat Loader", #selector(setDirectBoot(_:)), value: "flat"),
                             item("Mach-O Loader", #selector(setDirectBoot(_:)), value: "macho")]),
                         item("Boot Arguments…", #selector(chooseBootArgs))])
        _ = top("View", [item("Display (Applies on Next Start)", nil)] + displayItems() + [
                         .separator(),
                         submenu("Video Card (Applies on Next Start)", [
                             item("Onboard Mach64", #selector(setVideoCard(_:)), value: "mach64"),
                             item("Rage 128 Pro (Experimental)", #selector(setVideoCard(_:)), value: "rage128p"),
                             item("Radeon 7000 Mac Edition (Experimental)", #selector(setVideoCard(_:)), value: "radeon7000"),
                             item("Radeon 7000 in AGP Slot (Experimental)", #selector(setVideoCard(_:)), value: "radeon7000-agp")]),
                         item("Graphics (Applies on Next Start)", nil)]
                         + LaunchSettings.graphicsModes.map { item($0.1, #selector(setGraphics(_:)), value: $0.0) })
        _ = top("Debug", [item(Self.nextStart, nil),
                          item("Log Unmapped Accesses Instead of Stopping", #selector(toggleSurvey)),
                          item("Serial Output File…", #selector(chooseSerial)),
                          item("No Serial Output File", #selector(removeSerial))])
        let window = top("Window", [
            NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"),
            NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""),
            .separator()] + Self.windowScales.map { item("\($0)% Size", #selector(scaleWindow(_:)), tag: $0) })
        NSApplication.shared.mainMenu = main
        NSApplication.shared.windowsMenu = window
    }

    /// The CD-ROM drive's items, for the Drives menu and the drive's toolbar menu.
    private func cdItems() -> [NSMenuItem] {
        [item("CD/DVD Changes Apply Live", nil),
         item("Insert CD-ROM Image…", #selector(chooseCD)),
         submenu("Use CD/DVD Drive", [], delegate: true),
         item("Eject CD/DVD from Guest", #selector(ejectCD))]
    }

    private func usbItems() -> [NSMenuItem] {
        [item("USB Storage (Applies on Next Start)", nil),
         item("USB Disk Image…", #selector(chooseUSBImage)),
         submenu("Use USB Stick", [], delegate: true),
         item("No USB Storage", #selector(removeUSB))]
    }

    private func speedMenu() -> NSMenuItem {
        submenu("CPU Speed", LaunchSettings.cpuSpeeds.map { item(Self.speedLabel($0), #selector(setSpeed(_:)), value: $0) })
    }

    private func displayItems() -> [NSMenuItem] {
        LaunchSettings.displays.map { item($0.1, #selector(setDisplay(_:)), value: $0.0) }
    }

    private func networkItems() -> [NSMenuItem] {
        [item("Shared (NAT, DHCP)", #selector(setNetwork(_:)), value: "shared"),
         item("Off", #selector(setNetwork(_:)), value: "off"),
         submenu("Bridge to Interface", [], delegate: true)]
    }

    /// Menus filled when they open: the discs in this Mac's drives, and its network interfaces.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu.title == "My Machines" {
            let machines = MachineStore.machines
            if machines.isEmpty { menu.addItem(item("No Saved Machines", nil)) }
            for machine in machines {
                let entry = item(machine.name, #selector(chooseMachine(_:)), value: machine.name)
                entry.toolTip = machine.summary
                menu.addItem(entry)
            }
            menu.addItem(.separator())
            menu.addItem(item("Save Current as…", #selector(saveMachine)))
            menu.addItem(item("Manage Machines…", #selector(manageMachines)))
            return
        }
        if menu.title == "Bridge to Interface" {
            let names = LaunchSettings.networkInterfaces
            if names.isEmpty { menu.addItem(item("No Ethernet or Wi-Fi Interface", nil)) }
            for name in names { menu.addItem(item(name, #selector(setNetwork(_:)), value: name)) }
            return
        }
        if menu.title == "Use USB Stick" {
            let sticks = USBPhysicalMedium.availableSticks()
            if sticks.isEmpty { menu.addItem(item("No USB Stick in This Mac", nil)) }
            for stick in sticks {
                menu.addItem(item("\(stick.name) — \(stick.path) (\(stick.size / 1_000_000) MB)", #selector(useUSBStick(_:)), value: stick.path))
            }
            return
        }
        let discs = (try? PhysicalOpticalMedia.availableDiscs()) ?? []
        if discs.isEmpty { menu.addItem(item("No Disc in a Drive of This Mac", nil)) }
        for disc in discs { menu.addItem(item("\(disc.path) (\(disc.size / 1_048_576) MB)", #selector(useDrive(_:)), value: disc.path)) }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let value = menuItem.representedObject as? String
        func check(_ on: Bool) { menuItem.state = on ? .on : .off }
        switch menuItem.action {
        case #selector(togglePause): menuItem.title = shared.paused ? "Resume" : "Pause"; return !starting && !idle && !shared.poweredOff
        case #selector(reset): return !starting && !idle && !shared.poweredOff
        case #selector(start): return !starting && !changingCD
        case #selector(setMemory(_:)): check(menuItem.tag == settings.ramMiB)
        case #selector(chooseMachine(_:)): check(value == MachineStore.current)
        case #selector(manageMachines): return !MachineStore.machines.isEmpty
        case #selector(setTurbo(_:)): check(menuItem.tag == settings.turboLevel)
        case #selector(setProcessors(_:)): check(menuItem.tag == Int(settings.other["--cpus"] ?? "1"))
        case #selector(setSpeed(_:)): check(value == settings.cpuSpeed)
        case #selector(setVideoCard(_:)): check(value == (settings.other["--video-card"] ?? "mach64"))
        case #selector(setGraphics(_:)): check(value == settings.graphics)
        case #selector(setDisplay(_:)): check(value == settings.display)
        case #selector(toggleJIT): check(settings.jit)
        case #selector(toggleHostRoutines): check(settings.hostRoutines)
        case #selector(setNetwork(_:)):
            let current = !settings.network ? "off" : settings.other["--ethernet"] ?? "shared"
            check(value == current)
        case #selector(setDiskUnit(_:)):
            check(value == (settings.other["--disk-unit"] ?? "0"))
            // The disk and an IDE CD cannot both be IDE0 master.
            return settings.disk != nil && !(value == "0" && cdOnIDE0)
        case #selector(setCDBus(_:)):
            check(value == (settings.scsiCD == true ? "scsi" : settings.other["--cdrom-channel"] ?? "1"))
            return !changingCD && !(value == "0" && settings.disk != nil && settings.other["--disk-unit"] != "1")
        case #selector(bootDefault): check(settings.other["--boot-device"] == nil && settings.other["--direct-boot"] == nil)
        case #selector(chooseBootDevice): check(settings.other["--boot-device"] != nil)
        case #selector(setVerboseBoot(_:)): check(value == (settings.other["--verbose-boot"] ?? ""))
        case #selector(setDirectBoot(_:)): check(value == (settings.other["--direct-boot"] ?? ""))
        case #selector(chooseBootArgs): check(settings.other["--boot-args"] != nil); return settings.other["--direct-boot"] != nil
        case #selector(setJIT(_:)): check((value == "on") == settings.jit)
        case #selector(toggleSurvey): check(settings.survey == true)
        case #selector(removeSerial): return settings.serial != nil
        case #selector(removeNVRAM): return settings.nvram != nil
        case #selector(chooseCD): return !starting && !changingCD
        case #selector(useDrive(_:)): check(value == settings.physicalCD); return !starting && !changingCD
        case #selector(removeDisk): return settings.disk != nil
        case #selector(chooseUSBImage): check(settings.other["--usb-storage"].map { !$0.hasPrefix("/dev/") } ?? false)
        case #selector(useUSBStick(_:)): check(value == settings.other["--usb-storage"])
        case #selector(removeUSB): return settings.other["--usb-storage"] != nil
        case #selector(ejectCD): return !starting && !changingCD && (settings.cdrom != nil || settings.physicalCD != nil)
        case #selector(scaleWindow(_:)):
            check(window.map { abs($0.contentLayoutRect.width - guestSize.width * CGFloat(menuItem.tag) / 100) < 1 } ?? false)
            return fits(menuItem.tag)
        default: break
        }
        return true
    }

    // MARK: Actions

    private var guestSize: CGSize { shownSize == .zero ? CGSize(width: 640, height: 480) : shownSize }

    private func fits(_ percent: Int) -> Bool {
        guard let room = window?.screen?.visibleFrame.size else { return false }
        let scale = CGFloat(percent) / 100
        return guestSize.width * scale <= room.width && guestSize.height * scale + 60 <= room.height
    }

    @objc private func scaleWindow(_ sender: NSMenuItem) {
        let scale = CGFloat(sender.tag) / 100
        window?.setContentSize(NSSize(width: guestSize.width * scale, height: guestSize.height * scale))
    }

    /// Start BeigeBox again with the chosen options, once this run has stopped and written
    /// back its disk and NVRAM, so that the two never have the same images open.
    @objc private func start() {
        guard !changingCD else { return }
        if settings.rom == nil { chooseROM() }
        guard settings.rom != nil else { return }
        settings.save()
        view?.releaseInput()
        starting = true
        shared.paused = false
        shared.stop = true
        refreshToolbar()
    }

    @objc private func togglePause() {
        view?.releaseInput()
        shared.paused.toggle()
        shared.noteInput()
        refreshToolbar()
    }

    @objc private func reset() { shared.paused = false; shared.resetWanted = true; shared.noteInput() }

    @objc private func setVideoCard(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        change { $0.other["--video-card"] = value }
    }

    /// Machine ▸ Presets: one documented set-up per system, for the next Start.
    @objc private func applyPreset(_ sender: NSMenuItem) {
        guard LaunchSettings.presets.indices.contains(sender.tag) else { return }
        change { $0.apply(LaunchSettings.presets[sender.tag]) }
    }

    private func change(_ edit: (inout LaunchSettings) -> Void) {
        edit(&settings)
        settings.save()
        // A setting changed by hand: the set-up is no longer the saved machine as saved.
        if let name = MachineStore.current, MachineStore.machines.first(where: { $0.name == name })?.settings != settings.absolutePaths {
            MachineStore.current = nil
        }
        refreshToolbar()
    }

    /// Machine ▸ My Machines: a saved machine becomes the set-up for the next Start.
    @objc private func chooseMachine(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let machine = MachineStore.machines.first(where: { $0.name == name }) else { return }
        settings = machine.settings
        settings.save()
        MachineStore.current = name
        refreshToolbar()
    }

    @objc private func saveMachine() {
        view?.releaseInput()
        let entry = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        entry.stringValue = MachineStore.current
            ?? settings.disk.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? "My Beige G3"
        let alert = NSAlert()
        alert.messageText = "Save this machine as"
        alert.informativeText = "The ROM, disks, NVRAM file and every setting of the menus are saved under this name, and Machine ▸ My Machines lists it. A machine of the same name is replaced."
        alert.accessoryView = entry
        alert.window.initialFirstResponder = entry
        ["Save", "Cancel"].forEach { alert.addButton(withTitle: $0) }
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        MachineStore.save(settings, as: entry.stringValue)
        refreshToolbar()
    }

    @objc private func manageMachines() {
        view?.releaseInput()
        machineManager.changed = { [weak self] in self?.refreshToolbar() }
        machineManager.show()
    }

    private func choose(_ message: String) -> String? {
        view?.releaseInput()
        let panel = NSOpenPanel()
        panel.message = message
        panel.prompt = "Choose"
        guard panel.runModal() == .OK else { return nil }
        return panel.url?.path
    }

    @objc private func chooseROM() {
        if let rom = choose("Choose a Beige Power Macintosh G3 ROM (read only)") { change { $0.rom = rom } }
    }
    @objc private func chooseDisk() {
        if let disk = choose("Choose a hard disk image (it will be written to)") {
            change { $0.disk = disk; $0.other["--new-disk-mib"] = nil }
        }
    }
    @objc private func removeDisk() { change { $0.disk = nil; $0.other["--new-disk-mib"] = nil } }
    @objc private func chooseUSBImage() {
        if let image = choose("Choose a disk image for USB storage (it will be written to)") {
            change { $0.other["--usb-storage"] = image }
        }
    }
    @objc private func useUSBStick(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        view?.releaseInput()
        let alert = NSAlert()
        alert.messageText = "Give \(path) to the guest?"
        alert.informativeText = "At the next Start its volumes are unmounted from this Mac and the guest reads and writes the whole stick until BeigeBox quits. Anything on it can be lost; back it up first. macOS will ask for an administrator to open it."
        alert.addButton(withTitle: "Use USB Stick")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { change { $0.other["--usb-storage"] = path } }
    }
    @objc private func removeUSB() { change { $0.other["--usb-storage"] = nil } }
    @objc private func chooseCD() {
        if let cd = choose("Choose a CD-ROM image, such as an .iso file (read only)") { changeCD(image: cd, physical: nil) }
    }
    @objc private func useDrive(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { changeCD(image: nil, physical: path) }
    }
    @objc private func ejectCD() { changeCD(image: nil, physical: nil) }

    private func changeCD(image: String?, physical: String?) {
        guard !starting && !changingCD else { return }
        if idle || shared.finished || shared.poweredOff {
            change { $0.cdrom = image; $0.physicalCD = physical }
            return
        }
        view?.releaseInput()
        changingCD = true
        shared.requestCD(.init(image: image, physical: physical, scsi: startedWith.scsiCD == true,
                               channel: Int(startedWith.other["--cdrom-channel"] ?? "1") ?? 1))
        refreshToolbar()
    }

    /// NVRAM holds Open Firmware's settings (boot-device, boot-command, nvramrc) that an
    /// installer writes; the file keeps them from one run to the next (`--nvram`).
    @objc private func chooseNVRAM() {
        guard let path = choose("Choose an NVRAM file (8 KiB; it is written back as the machine runs)") else { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        if size != 8192 {
            let alert = NSAlert()
            alert.messageText = "\(URL(fileURLWithPath: path).lastPathComponent) is not an NVRAM file"
            alert.informativeText = "An NVRAM file is exactly 8192 bytes; this one is \(size). Choose another file."
            alert.runModal()
            return
        }
        change { $0.nvram = path }
    }

    /// An NVRAM file that does not exist yet: the next Start begins with empty NVRAM and writes it there.
    @objc private func newNVRAM() {
        view?.releaseInput()
        let panel = NSSavePanel()
        panel.message = "Name the new NVRAM file; Start begins with empty NVRAM and keeps it there"
        panel.nameFieldStringValue = settings.disk.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent + ".nvram" } ?? "BeigeBox.nvram"
        if let disk = settings.disk { panel.directoryURL = URL(fileURLWithPath: disk).deletingLastPathComponent() }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            let alert = NSAlert()
            alert.messageText = "\(url.lastPathComponent) already exists"
            alert.informativeText = "To use it, choose Machine > NVRAM File…. BeigeBox does not replace an NVRAM file."
            alert.runModal()
            return
        }
        change { $0.nvram = url.path }
    }

    @objc private func removeNVRAM() { change { $0.nvram = nil } }

    /// Every option of the next Start as one command line, to read, copy or edit by hand:
    /// options with no menu (`--boot-args`, `--boot-device`, `--disk-unit`, …) included.
    @objc private func editCommandLine() {
        view?.releaseInput()
        let field = NSTextField(string: settings.commandLine)
        field.frame = NSRect(x: 0, y: 0, width: 620, height: 110)
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        var text = field.stringValue
        while true {
            let alert = NSAlert()
            alert.messageText = "Command-Line Options"
            alert.informativeText = "The options the next Start runs, as on a command line; see BeigeBox --help. "
                + "--steps, --screenshot and --trace belong to a single run and are not kept. "
                + "The display is chosen in View, the serial output file in Debug."
            field.stringValue = text
            alert.accessoryView = field
            alert.addButton(withTitle: "Apply")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            text = field.stringValue
            do {
                let options = try LaunchSettings.parse(text)
                var environment: [String: String] = [:]
                if !settings.display.isEmpty { environment["BEIGEBOX_DISPLAY"] = settings.display }
                if let turbo = settings.turbo { environment["BEIGEBOX_TURBO"] = String(turbo) }
                if let serial = settings.serial { environment["BEIGEBOX_SERIAL"] = serial }
                change { $0 = LaunchSettings(options: options, environment: environment) }
                return
            } catch {
                let problem = NSAlert()
                problem.messageText = "These options cannot be used"
                problem.informativeText = "\(error)"
                problem.runModal()
            }
        }
    }

    /// A blank image is made by the next Start (`--new-disk-mib`); an existing file is never overwritten.
    @objc private func newDisk() {
        view?.releaseInput()
        let panel = NSSavePanel()
        panel.message = "Name the new hard disk image; Start creates it blank"
        panel.nameFieldStringValue = "BeigeBox.img"
        let size = NSPopUpButton()
        Self.blankDisks.forEach { size.addItem(withTitle: $0.0) }
        size.selectItem(at: 2)
        panel.accessoryView = size
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path
        if FileManager.default.fileExists(atPath: path) {
            let alert = NSAlert()
            alert.messageText = "\(url.lastPathComponent) already exists"
            alert.informativeText = "BeigeBox never overwrites a disk image. Choose another name."
            alert.runModal()
            return
        }
        change { $0.disk = path; $0.other["--new-disk-mib"] = String(Self.blankDisks[size.indexOfSelectedItem].1) }
    }

    @objc private func setTurbo(_ sender: NSMenuItem) { change { $0.turbo = sender.tag } }
    @objc private func setProcessors(_ sender: NSMenuItem) { change { $0.other["--cpus"] = sender.tag == 1 ? nil : String(sender.tag) } }
    @objc private func setMemory(_ sender: NSMenuItem) { change { $0.ramMiB = sender.tag } }
    @objc private func setSpeed(_ sender: NSMenuItem) { change { $0.cpuSpeed = sender.representedObject as? String ?? "1" } }
    @objc private func setGraphics(_ sender: NSMenuItem) { change { $0.graphics = sender.representedObject as? String ?? "mach" } }
    @objc private func setDisplay(_ sender: NSMenuItem) { change { $0.display = sender.representedObject as? String ?? "" } }
    @objc private func toggleJIT() { change { $0.jit.toggle() } }
    @objc private func toggleHostRoutines() { change { $0.hostRoutines.toggle() } }
    @objc private func setJIT(_ sender: NSMenuItem) { change { $0.jit = sender.representedObject as? String == "on" } }

    private var cdOnIDE0: Bool {
        settings.scsiCD != true && settings.other["--cdrom-channel"] == "0"
    }

    /// Shared NAT, off, or a bridge onto one of this Mac's interfaces (which needs BPF access).
    @objc private func setNetwork(_ sender: NSMenuItem) {
        let value = sender.representedObject as? String ?? "shared"
        change {
            $0.network = value != "off"
            $0.other["--ethernet"] = value == "shared" || value == "off" ? nil : value
        }
    }

    @objc private func setDiskUnit(_ sender: NSMenuItem) {
        change { $0.other["--disk-unit"] = sender.representedObject as? String == "1" ? "1" : nil }
    }

    @objc private func setCDBus(_ sender: NSMenuItem) {
        let value = sender.representedObject as? String
        change {
            $0.scsiCD = value == "scsi" ? true : nil
            $0.other["--cdrom-channel"] = value == "0" ? "0" : nil
        }
    }

    /// The boot settings kept in NVRAM, or the ROM's default when there are none.
    @objc private func bootDefault() {
        change { for key in ["--boot-device", "--boot-file", "--boot-command", "--direct-boot", "--boot-args"] { $0.other[key] = nil } }
    }

    /// Text fields in an alert; nil when cancelled.
    private func ask(_ title: String, _ info: String, _ fields: [(String, String)]) -> [String]? {
        view?.releaseInput()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        let inputs = fields.map { field -> NSTextField in
            let input = NSTextField(string: field.1)
            input.placeholderString = field.0
            input.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            input.widthAnchor.constraint(equalToConstant: 460).isActive = true
            return input
        }
        let stack = NSStackView(views: zip(fields, inputs).flatMap { [NSTextField(labelWithString: $0.0.0), $0.1] })
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(x: 0, y: 0, width: 460, height: CGFloat(fields.count) * 48)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = inputs.first
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return inputs.map { $0.stringValue.trimmingCharacters(in: .whitespaces) }
    }

    /// `--boot-device`, `--boot-file` and `--boot-command`: Open Firmware's boot variables for
    /// the next Start, without changing the NVRAM file.
    @objc private func chooseBootDevice() {
        guard let answers = ask("Open Firmware Boot Device",
                                "An explicit Open Firmware device, partition or file for the next Start; the NVRAM "
                                + "file is not changed. Leave the device empty to boot as NVRAM says.",
                                [("Boot device (--boot-device)", settings.other["--boot-device"] ?? ""),
                                 ("Boot file (--boot-file)", settings.other["--boot-file"] ?? ""),
                                 ("Boot command (--boot-command), default boot", settings.other["--boot-command"] ?? "")])
        else { return }
        change {
            let device = answers[0].isEmpty ? nil : answers[0]
            $0.other["--boot-device"] = device
            $0.other["--boot-file"] = device == nil || answers[1].isEmpty ? nil : answers[1]
            $0.other["--boot-command"] = device == nil || answers[2].isEmpty ? nil : answers[2]
            if device != nil { $0.other["--direct-boot"] = nil; $0.other["--boot-args"] = nil }
        }
    }

    /// `--direct-boot`: load the medium's Apple_Rhapsody_Loader partition directly, with the
    /// firmware answered by BeigeBox; always interpreted.
    @objc private func setDirectBoot(_ sender: NSMenuItem) {
        let mode = sender.representedObject as? String ?? ""
        change {
            $0.other["--direct-boot"] = mode.isEmpty ? nil : mode
            if mode.isEmpty { $0.other["--boot-args"] = nil } else {
                for key in ["--boot-device", "--boot-file", "--boot-command"] { $0.other[key] = nil }
            }
        }
    }

    @objc private func chooseBootArgs() {
        guard let answers = ask("Boot Arguments", "The argument string the direct-booted loader receives, such as -v for a verbose boot.",
                                [("Boot arguments (--boot-args)", settings.other["--boot-args"] ?? "")]) else { return }
        change { $0.other["--boot-args"] = answers[0].isEmpty ? nil : answers[0] }
    }

    @objc private func setVerboseBoot(_ sender: NSMenuItem) {
        let value = sender.representedObject as? String ?? ""
        change { $0.other["--verbose-boot"] = value.isEmpty ? nil : value }
    }

    @objc private func toggleSurvey() { change { $0.survey = $0.survey == true ? nil : true } }

    @objc private func chooseSerial() {
        view?.releaseInput()
        let panel = NSSavePanel()
        panel.message = "Name the file the guest's serial output is saved to"
        panel.nameFieldStringValue = "BeigeBox-serial.txt"
        guard panel.runModal() == .OK, let path = panel.url?.path else { return }
        change { $0.serial = path }
    }

    @objc private func removeSerial() { change { $0.serial = nil } }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.start, .pause, .reset, .rom, .disk, .cd, .usb, .speed, .jit, .display, .flexibleSpace, .status, .hint]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let made: NSToolbarItem
        switch id {
        case .cd, .usb, .speed, .jit, .display:
            let menuItem = NSMenuToolbarItem(itemIdentifier: id)
            let menu = NSMenu()
            switch id {
            case .usb:
                usbItems().forEach(menu.addItem)
                menuItem.toolTip = "USB storage: choose a USB stick or disk image (applies on next Start)"
            case .cd:
                cdItems().forEach(menu.addItem)
                menuItem.toolTip = "CD-ROM drive: an image file or a disc in one of this Mac's drives"
            case .speed:
                speedMenu().submenu?.items.forEach { $0.menu?.removeItem($0); menu.addItem($0) }
                menuItem.toolTip = "CPU speed: guest instructions per guest second (applies on next Start)"
            case .jit:
                menu.addItem(item("JIT Compiler (PowerPC → ARM64)", #selector(setJIT(_:)), value: "on"))
                menu.addItem(item("Interpreter", #selector(setJIT(_:)), value: "off"))
                menuItem.toolTip = "How PowerPC code runs (applies on next Start)"
            default:
                displayItems().forEach(menu.addItem)
                menuItem.toolTip = "The display attached to the Rage Pro (applies on next Start)"
            }
            menuItem.menu = menu
            made = menuItem
        case .status, .hint:
            let label = NSTextField(labelWithString: "")
            label.font = .preferredFont(forTextStyle: .callout)
            label.lineBreakMode = .byTruncatingTail
            label.widthAnchor.constraint(lessThanOrEqualToConstant: id == .status ? 360 : 200).isActive = true
            made = NSToolbarItem(itemIdentifier: id)
            made.view = label
            if id == .status { statusLabel = label } else { hintLabel = label }
        default:
            made = NSToolbarItem(itemIdentifier: id)
            made.isBordered = true
            made.autovalidates = false
            made.target = self
            switch id {
            case .rom: made.action = #selector(chooseROM)
            case .disk: made.action = #selector(chooseDisk); made.toolTip = "Hard disk image on IDE (it will be written to)"
            case .start: made.action = #selector(start); made.toolTip = "Start BeigeBox again with the chosen ROM, disks and settings"
            case .pause: made.action = #selector(togglePause)
            default: made.action = #selector(reset); made.toolTip = "Restart the guest, as its reset line would"
            }
        }
        made.label = id.rawValue
        toolbarItems[id] = made
        refreshToolbar()
        return made
    }

    /// Titles that follow the settings and the machine: the drives' names, Pause or Resume,
    /// what is waiting for the next Start, and the capture hint.
    func refreshToolbar() {
        func name(_ path: String?) -> String? { path.map { URL(fileURLWithPath: $0).lastPathComponent } }
        toolbarItems[.rom]?.title = name(settings.rom) ?? "ROM…"
        toolbarItems[.rom]?.toolTip = settings.rom.map { "ROM: " + URL(fileURLWithPath: $0).lastPathComponent } ?? "The Beige G3 ROM that Start runs"
        toolbarItems[.disk]?.title = name(settings.disk) ?? "Hard Disk…"
        toolbarItems[.cd]?.title = settings.cdName ?? "CD-ROM…"
        toolbarItems[.usb]?.title = name(settings.other["--usb-storage"]).map { "USB: " + $0 } ?? "USB…"
        toolbarItems[.speed]?.title = "\(settings.cpuSpeed)×"
        toolbarItems[.jit]?.title = settings.jit ? "JIT" : "Interpreter"
        toolbarItems[.display]?.title = ["hd": "HD", "xhd": "XHD"][settings.display] ?? "21\""
        toolbarItems[.start]?.title = "Start"
        toolbarItems[.pause]?.title = shared.paused ? "Resume" : "Pause"
        toolbarItems[.reset]?.title = "Reset"
        toolbarItems[.start]?.isEnabled = !starting && !changingCD
        for id in [NSToolbarItem.Identifier.pause, .reset] { toolbarItems[id]?.isEnabled = !starting && !idle && !shared.poweredOff }
        let notice = starting ? "Starting…"
            : changingCD ? "Changing CD/DVD…"
            : shared.poweredOff ? "Powered Off"
            : idle ? ""
            : shared.paused ? "Paused"
            : settings != startedWith ? "Changes apply on next Start" : ""
        if statusLabel?.stringValue != notice { statusLabel?.stringValue = notice; statusLabel?.toolTip = notice }
        let hint = view?.captured == true ? "(esc)ape key exits mouse" : ""
        if hintLabel?.stringValue != hint { hintLabel?.stringValue = hint }
    }
}

/// The window's diagnostic text. Unless it is selectable (a stop report to copy), clicks on
/// it go to the guest view beneath, which captures the mouse: a centred text field that
/// took the click left a guest whose display had gone to sleep unreachable.
final class PassThroughLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { isSelectable ? super.hitTest(point) : nil }
}
