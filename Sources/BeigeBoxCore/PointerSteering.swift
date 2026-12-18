/// Turns the pixels the guest's pointer still has to travel into mouse counts by watching
/// where its hardware cursor goes. Mac OS X accelerates every report by its size alone
/// (IOHIDFamily-172.8 IOHIPointing ScaleAxes: the long axis plus half the short one, looked
/// up in a curve that also depends on the user's tracking speed), so host motion that was
/// already accelerated by macOS, sent as counts, is accelerated twice — more so when several
/// host events fall into one 11 ms autopoll. Instead, the pixels per count are learnt for each
/// report size, and each report asks for what is still owed.
struct PointerSteering {
    /// Pixels per count seen for each report size (index = size, up to 63 + 63 / 2).
    var gains = [Double?](repeating: nil, count: 95)
    /// Where the pointer was when the last report was chosen.
    var last: (x: Int, y: Int)?
    /// The last report, and whether a poll has already passed without the pointer moving.
    var sent: (dx: Int, dy: Int, waited: Bool)?

    static func size(_ x: Int, _ y: Int) -> Int { max(abs(x), abs(y)) + min(abs(x), abs(y)) / 2 }

    /// Reports may grow only to twice the largest size seen, so an unknown curve is never
    /// guessed at far beyond what has been measured.
    private var largestSeen: Int { gains.lastIndex { $0 != nil } ?? 2 }

    /// The gain for `size`: as seen, else between the nearest sizes seen, else 1.
    func gain(_ size: Int) -> Double {
        if let g = gains[size] { return g }
        let below = gains[..<size].lastIndex { $0 != nil }, above = gains[(size + 1)...].firstIndex { $0 != nil }
        switch (below, above) {
        case let (b?, a?): return gains[b]! + (gains[a]! - gains[b]!) * Double(size - b) / Double(a - b)
        case let (b?, nil): return gains[b]!
        case let (nil, a?): return gains[a]!
        default: return 1
        }
    }

    /// Account for what the last report did to the pointer at `at`, then choose the next
    /// report toward `owed` (pixels, reduced by the movement seen). Nil = send nothing now.
    mutating func next(at: (x: Int, y: Int, width: Int, height: Int), owed: inout (x: Int, y: Int)) -> (dx: Int, dy: Int)? {
        if let s = sent, let last {
            let mx = at.x - last.x, my = at.y - last.y
            // The guest may not have moved its cursor yet: give it one more poll.
            if mx == 0 && my == 0 && !s.waited { sent?.waited = true; return nil }
            owed.x -= mx; owed.y -= my
            // An axis that stops at the edge of the screen is pinned there.
            let edgeX = s.dx < 0 ? at.x <= 0 : s.dx > 0 && at.x >= at.width - 64
            let edgeY = s.dy < 0 ? at.y <= 0 : s.dy > 0 && at.y >= at.height - 64
            if edgeX && mx == 0 { owed.x = 0 }
            if edgeY && my == 0 { owed.y = 0 }
            if (mx != 0 || my != 0) && !edgeX && !edgeY {
                let asked = Self.size(s.dx, s.dy), seen = Double(Self.size(mx, my)) / Double(asked)
                gains[asked] = gains[asked].map { ($0 * 3 + seen) / 4 } ?? seen
            }
        }
        sent = nil
        last = (at.x, at.y)
        let wanted = Self.size(owed.x, owed.y)
        guard wanted > 0 else { return nil }
        // The largest report whose movement does not pass what is owed.
        var best = 1
        for size in 1...min(gains.count - 1, 2 * largestSeen) where Double(size) * gain(size) <= Double(wanted) + 0.5 {
            best = size
        }
        let scale = Double(best) / Double(wanted)
        var pick = (dx: Int((Double(owed.x) * scale).rounded()), dy: Int((Double(owed.y) * scale).rounded()))
        pick = (max(-63, min(63, pick.dx)), max(-63, min(63, pick.dy)))
        if pick == (0, 0) { pick = (owed.x.signum(), owed.y.signum()) }
        sent = (pick.dx, pick.dy, false)
        return pick
    }
}
