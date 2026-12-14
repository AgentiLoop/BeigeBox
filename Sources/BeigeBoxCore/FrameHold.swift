/// When the live window takes a new picture of a guest that is drawing.
///
/// The guest paints a large redraw over many of its frames, and a picture taken in the
/// middle shows it half done. So the picture is not video memory at a moment of the
/// display's choosing: one is taken each time the guest has finished drawing, which is when
/// it has not written video memory for `settled` cycles, and the window shows the newest.
/// A guest that never pauses — a redraw longer than anyone should wait for, a game — must
/// still be seen: its picture is taken anyway after `longest` cycles, and from then on every
/// `interval` cycles until it does pause.
///
/// All times are guest cycles, so a host that is held up neither shows an unfinished redraw
/// nor hides a finished one. The rule and the two-stage limit are those of ../MacXT
/// (`Emulator.run`: 1.0 guest second, then 0.1); how long a pause ends a redraw depends on
/// the guest's system and is the caller's to measure.
public struct FrameHold {
    public let settled: UInt64
    public let longest: UInt64
    public let interval: UInt64
    /// Video memory was written since the last picture.
    public private(set) var isDrawing = false
    /// Guest cycles at the first and latest writes of the redraw in progress.
    private var since: UInt64 = 0, lastWrite: UInt64 = 0
    /// How long the redraw in progress may last before its picture is taken anyway.
    private var limit: UInt64

    public init(settled: UInt64, longest: UInt64, interval: UInt64) {
        self.settled = settled
        self.longest = longest
        self.interval = interval
        limit = longest
    }

    /// A redraw is in progress that has not yet outlasted `longest`: its picture is being
    /// held back for it to finish.
    public var isHolding: Bool { isDrawing && limit == longest }

    /// The guest ran from `from` to `now`, and `wrote` says whether it wrote video memory
    /// meanwhile. True when a picture is to be taken now.
    public mutating func ran(from: UInt64, to now: UInt64, wrote: Bool) -> Bool {
        if wrote {
            lastWrite = now
            if !isDrawing { isDrawing = true; since = from }
        }
        guard isDrawing else { return false }
        if !wrote && now &- lastWrite >= settled {
            isDrawing = false
            limit = longest
            return true
        }
        if now &- since >= limit {
            // What is there now is shown; anything written after it starts the count again.
            isDrawing = false
            limit = interval
            return true
        }
        return false
    }

    /// The machine was reset: its cycle count starts again and nothing is being drawn.
    public mutating func reset() {
        isDrawing = false
        limit = longest
    }
}

/// Prefer settled redraws, but bound continuous drawing by host display slots.
public struct FramePresentation {
    private let interval: Double
    private var next = 0.0
    private var dirtySince: Double?

    public init(interval: Double = 1.0 / 60.0) { self.interval = interval }

    public mutating func due(at now: Double, wrote: Bool, settled: Bool) -> Bool {
        if wrote && dirtySince == nil { dirtySince = now }
        guard now >= next else { return false }
        if !settled {
            guard let dirtySince, next > 0 || now - dirtySince >= interval else { return false }
        }
        next = (now / interval).rounded(.down) * interval + interval
        dirtySince = nil
        return true
    }

    /// Time until a pending picture can be captured, including the initial settling window.
    public func pendingDelay(at now: Double) -> Double? {
        guard let dirtySince else { return nil }
        let deadline = next > 0 ? next : dirtySince + interval
        return max(0, deadline - now)
    }

    public mutating func reset() {
        next = 0
        dirtySince = nil
    }
}
