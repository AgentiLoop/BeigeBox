/// Turns the pixels the guest's pointer still has to travel into mouse counts by watching
/// where its hardware cursor goes, as ../MacXT sends NeXTSTEP one paced record at a time.
///
/// Mac OS X 10.4 (IOHIDFamily-172.8) does two things to each report. IOHIPointing ScaleAxes
/// accelerates it by its size alone (the long axis plus half the short one, on a curve that
/// depends on the user's tracking speed). IOHIDSystem::relativePointerEventGated then, with a
/// framebuffer that reports vertical blanks, posts the movement at the next blank and, for a
/// report arriving less than a frame after the previous one, multiplies it by the frame time
/// over the time since the last posted move. Reports at uneven short intervals therefore jump
/// by several times their size. So reports go out at most every other autopoll (22 ms, longer
/// than a 60 Hz frame): each is then posted on its own, unscaled by time, and shows up as one
/// cursor movement a frame or so later, matched to the reports in the order they were sent.
/// The pixels per count are learnt for each report size from those movements.
struct PointerSteering {
    /// Pixels per count seen for each report size (index = size, up to 63 + 63 / 2).
    var gains = [Double?](repeating: nil, count: 95)
    /// Where the pointer was at the last poll.
    var last: (x: Int, y: Int)?
    /// Reports sent whose movement has not been seen yet, oldest first, with the polls waited.
    var outstanding: [(dx: Int, dy: Int, polls: Int)] = []
    /// Polls since the last report was chosen.
    var sincePolled = 2

    /// Autopolls between reports.
    static let spacing = 2
    /// Polls after which a report that moved nothing is taken to have moved nothing.
    static let patience = 6

    static func size(_ x: Int, _ y: Int) -> Int { max(abs(x), abs(y)) + min(abs(x), abs(y)) / 2 }

    var busy: Bool { !outstanding.isEmpty }

    /// Forget where the pointer was and what is under way (the guest stopped showing its cursor).
    mutating func forget() { last = nil; outstanding = [] }

    /// Reports may grow only to twice the largest size seen, so an unknown curve is never
    /// guessed at far beyond what has been measured.
    private var largestSeen: Int { gains.lastIndex { $0 != nil } ?? 2 }

    /// The gain for `size`: as seen, else between the nearest sizes seen. Beyond the largest
    /// size seen it is taken to grow in proportion to the size, more than Mac OS X's curves
    /// do, so an unmeasured report moves less than expected rather than overshooting.
    func gain(_ size: Int) -> Double {
        if let g = gains[size] { return g }
        let below = gains[..<size].lastIndex { $0 != nil }, above = gains[(size + 1)...].firstIndex { $0 != nil }
        switch (below, above) {
        case let (b?, a?): return gains[b]! + (gains[a]! - gains[b]!) * Double(size - b) / Double(a - b)
        case let (b?, nil): return gains[b]! * Double(size) / Double(max(1, b))
        case let (nil, a?): return gains[a]!
        default: return 1
        }
    }

    /// One autopoll with the pointer at `at`: account for any movement of the oldest report
    /// under way, then, if it is time and `canSend`, choose the next report toward `owed`
    /// (pixels, reduced by the movement seen). Nil = send nothing now.
    mutating func next(at: (x: Int, y: Int, width: Int, height: Int), owed: inout (x: Int, y: Int),
                       canSend: Bool = true) -> (dx: Int, dy: Int)? {
        let mx = last.map { at.x - $0.x } ?? 0, my = last.map { at.y - $0.y } ?? 0
        last = (at.x, at.y)
        sincePolled += 1
        if var s = outstanding.first {
            // An axis that does not move at the edge of the screen is pinned there.
            let edgeX = s.dx < 0 ? at.x <= 0 : s.dx > 0 && at.x >= at.width - 64
            let edgeY = s.dy < 0 ? at.y <= 0 : s.dy > 0 && at.y >= at.height - 64
            s.polls += 1
            if mx != 0 || my != 0 {
                outstanding.removeFirst()
                owed.x -= mx; owed.y -= my
                if edgeX && mx == 0 { owed.x = 0 }
                if edgeY && my == 0 { owed.y = 0 }
                if !edgeX && !edgeY && mx.signum() * s.dx.signum() >= 0 && my.signum() * s.dy.signum() >= 0 {
                    let asked = Self.size(s.dx, s.dy), seen = Double(Self.size(mx, my)) / Double(asked)
                    gains[asked] = min(16, max(1.0 / 16, gains[asked].map { ($0 * 3 + seen) / 4 } ?? seen))
                }
            } else if s.polls >= Self.patience {
                outstanding.removeFirst()
                if edgeX { owed.x = 0 }
                if edgeY { owed.y = 0 }
            } else {
                outstanding[0] = s
            }
        }
        guard canSend, sincePolled >= Self.spacing, outstanding.count < 2 else { return nil }
        // What is still owed beyond what the reports under way are expected to move.
        var rest = (x: Double(owed.x), y: Double(owed.y))
        for o in outstanding {
            let g = gain(Self.size(o.dx, o.dy))
            rest.x -= Double(o.dx) * g; rest.y -= Double(o.dy) * g
        }
        if rest.x * Double(owed.x) <= 0 { rest.x = 0 }
        if rest.y * Double(owed.y) <= 0 { rest.y = 0 }
        let wanted = max(abs(rest.x), abs(rest.y)) + min(abs(rest.x), abs(rest.y)) / 2
        guard wanted >= 0.5 else { return nil }
        // The largest report whose movement does not pass what is owed.
        var best = 1
        for size in 1...min(gains.count - 1, 2 * largestSeen) where Double(size) * gain(size) <= wanted + 0.5 {
            best = size
        }
        let scale = Double(best) / wanted
        var pick = (dx: Int((rest.x * scale).rounded()), dy: Int((rest.y * scale).rounded()))
        pick = (max(-63, min(63, pick.dx)), max(-63, min(63, pick.dy)))
        if pick == (0, 0) { pick = (Int(rest.x.rounded()).signum(), Int(rest.y.rounded()).signum()) }
        if pick == (0, 0) { return nil }
        outstanding.append((pick.dx, pick.dy, 0))
        sincePolled = 0
        return pick
    }
}
