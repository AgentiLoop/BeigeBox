/// Mac OS X's pointer acceleration for an ADB mouse, so host motion can be sent as the
/// counts that move the guest's pointer by exactly the pixels wanted, as ../MacXT does for
/// NeXTSTEP (its `MouseRecord.toward`).
///
/// IOHIDFamily-172.8 (Mac OS X 10.4), IOHIPointing.cpp: AppleADBMouse has no acceleration
/// table of its own, so `copyAccelerationTable` gives IOHIPointing's built-in one;
/// `setupForAcceleration` turns it into line segments with `SetupAcceleration` for the user's
/// tracking speed, scaled by the mouse's resolution over 67 frames a second and 96 pixels to
/// the inch; `ScaleAxes` then multiplies each report by the segment's gain for its size, the
/// long axis plus half the short one, carrying the fractions of a pixel. Both are ported here
/// in the same 16.16 fixed point. Measured in Tiger 10.4.11 at 400 counts to the inch: eight
/// reports of 1, 2, ... 127 counts moved the hardware cursor within one pixel of this model
/// with tracking speed 0.3125 (sum of squared errors 10 over 17 sizes; the USB table and other
/// speeds fit far worse).
public struct PointerCurve: Sendable {
    /// (device units the segment reaches, slope, intercept), as IOHIPointing's CursorDeviceSegment.
    let segments: [(devUnits: Int64, slope: Int64, intercept: Int64)]

    /// IOHIPointing::copyAccelerationTable's built-in table: default scale 0.5, then curves
    /// for acceleration 0 (one point, 1:1) and 1, as (speed, cursor speed) points.
    static let builtInTable: [UInt8] = [
        0x00, 0x00, 0x80, 0x00, 0x40, 0x32, 0x30, 0x30, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
        0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00,
        0x71, 0x3B, 0x00, 0x00, 0x60, 0x00, 0x00, 0x04, 0x4E, 0xC5, 0x00, 0x10, 0x80, 0x00, 0x00, 0x0C,
        0x00, 0x00, 0x00, 0x5F, 0x00, 0x00, 0x00, 0x16, 0xEC, 0x4F, 0x00, 0x8B, 0x00, 0x00, 0x00, 0x1D,
        0x3B, 0x14, 0x00, 0x94, 0x80, 0x00, 0x00, 0x22, 0x76, 0x27, 0x00, 0x96, 0x00, 0x00, 0x00, 0x24,
        0x62, 0x76, 0x00, 0x96, 0x00, 0x00, 0x00, 0x26, 0x00, 0x00, 0x00, 0x96, 0x00, 0x00, 0x00, 0x28,
        0x00, 0x00, 0x00, 0x96, 0x00, 0x00]

    /// Mac OS X 10.4 for a mouse of `resolution` counts to the inch, at `tracking` speed
    /// (System Preferences' Tracking Speed, HIDMouseAcceleration; 0.3125 measured in Tiger).
    public init(resolution: Int, tracking: Double) {
        let fixed: (Int) -> Int64 = { Int64($0) << 16 }
        segments = Self.setup(Self.builtInTable, desired: Int64(tracking * 65536),
                              devScale: Self.divide(fixed(resolution), fixed(67)),
                              crsrScale: Self.divide(fixed(96), fixed(67)))
    }

    // IOFixedMultiply / IOFixedDivide (C: 64-bit product shifted, quotient truncated).
    static func multiply(_ a: Int64, _ b: Int64) -> Int64 { (a * b) >> 16 }
    static func divide(_ a: Int64, _ b: Int64) -> Int64 { (a << 16) / b }

    /// SetupAcceleration (IOHIPointing.cpp), for tables of the built-in table's layout.
    static func setup(_ t: [UInt8], desired requested: Int64, devScale: Int64, crsrScale: Int64)
        -> [(devUnits: Int64, slope: Int64, intercept: Int64)] {
        func r32(_ i: Int) -> Int64 { Int64(Int32(bitPattern: UInt32(t[i]) << 24 | UInt32(t[i + 1]) << 16 | UInt32(t[i + 2]) << 8 | UInt32(t[i + 3]))) }
        func r16(_ i: Int) -> Int { Int(t[i]) << 8 | Int(t[i + 1]) }
        func interpolate(_ x1: Int64, _ y1: Int64, _ x2: Int64, _ y2: Int64, _ x3: Int64, _ y3: Int64,
                         _ scale: Int64, _ lower: Bool) -> Int64 {
            let slope = divide(y2 - y1, x2 - x1), intercept = y1 - multiply(slope, x1)
            let y = intercept + multiply(slope, x3)
            return lower ? y3 - multiply(scale, y3 - y) : y + multiply(scale, y3 - y)
        }
        var scale = r32(0), desired = requested
        // Normalize the table's default (scale) to 0.5.
        if desired > 0x8000 { desired = (multiply(desired - 0x8000, 0x10000 - scale) << 1) + scale }
        else { desired = multiply(desired, scale) << 1 }
        var p = 8, count = r16(p)
        p += 2
        scale = 1 << 16
        var low: Int?, lowAccl: Int64 = 0, lowPoints = 0
        var high = 0, highAccl: Int64 = 0, highPoints = 0
        while true { // find the curves bracketing the desired value
            highAccl = r32(p); highPoints = r16(p + 4); p += 6; high = p
            if desired <= highAccl { break }
            count -= 1
            if count == 0 { scale = highAccl != 0 ? divide(desired, highAccl) : 0; low = nil; break }
            low = high; lowAccl = highAccl; lowPoints = highPoints
            p = high + lowPoints * 8
        }
        if low != nil { scale = highAccl == lowAccl ? 0 : divide(desired - lowAccl, highAccl - lowAccl) }
        else { low = high; lowAccl = highAccl; lowPoints = 0 }
        var lp = low!, hp = high
        var lowerX = r32(lp), lowerY = r32(lp + 4); lp += 8
        var upperX = r32(hp), upperY = r32(hp + 4); hp += 8
        var x1: Int64 = 0, y1: Int64 = 0, prevX1: Int64 = 0, prevY1: Int64 = 0
        var scaledX1: Int64 = 0, scaledY1: Int64 = 0
        var segments: [(devUnits: Int64, slope: Int64, intercept: Int64)] = []
        repeat {
            let lower = lowPoints != 0 && (highPoints == 0 || lowerX <= upperX)
            let x2, y2, x3, y3: Int64
            if lower {
                (x2, y2, x3, y3) = (upperX, upperY, lowerX, lowerY)
                if lowPoints != 0 { lowPoints -= 1; if lowPoints != 0 { lowerX = r32(lp); lowerY = r32(lp + 4); lp += 8 } }
            } else {
                (x2, y2, x3, y3) = (lowerX, lowerY, upperX, upperY)
                if highPoints != 0 { highPoints -= 1; if highPoints != 0 { upperX = r32(hp); upperY = r32(hp + 4); hp += 8 } }
            }
            let scaledX2 = multiply(devScale, x3)
            let scaledY2 = multiply(crsrScale, interpolate(x1, y1, x2, y2, x3, y3, scale, lower))
            let slope = scaledX2 == scaledX1 ? 0 : divide(scaledY2 - scaledY1, scaledX2 - scaledX1)
            segments.append((lowPoints != 0 || highPoints != 0 ? scaledX2 : 0x7FFF_FFFF, slope,
                             scaledY2 - multiply(slope, scaledX2)))
            scaledX1 = scaledX2; scaledY1 = scaledY2
            if lowPoints != 0 && highPoints != 0 {
                prevX1 = x1; prevY1 = y1
                if lowerX <= upperX { x1 = x3; y1 = y3 }
            } else {
                let (sx, sy) = (x1, y1)
                x1 = prevX1; y1 = prevY1; prevX1 = sx; prevY1 = sy
            }
        } while lowPoints != 0 || highPoints != 0
        return segments
    }

    /// The pixels (fractions included) Mac OS X moves its pointer for a report of `dx`, `dy`
    /// counts: ScaleAxes before its fractions are carried.
    public func pixels(dx: Int, dy: Int) -> (x: Double, y: Double) {
        let x = Int64(dx) << 16, y = Int64(dy) << 16, ax = abs(x), ay = abs(y)
        let magnitude = ax > ay ? ax + ay / 2 : ay + ax / 2
        guard magnitude != 0 else { return (0, 0) }
        let segment = segments.first { magnitude <= $0.devUnits } ?? segments[segments.count - 1]
        let scale = Self.divide(segment.intercept + Self.multiply(magnitude, segment.slope), magnitude)
        return (Double(Self.multiply(x, scale)) / 65536, Double(Self.multiply(y, scale)) / 65536)
    }

    /// The report (at most `limit` counts an axis) that moves the pointer furthest toward
    /// `x`, `y` pixels without passing either, and what it moves; nil when even one count
    /// would pass. Reports point the way of the wanted move, at each size up to the limit.
    public func report(toward x: Double, _ y: Double, limit: Int) -> (dx: Int, dy: Int, x: Double, y: Double)? {
        let longest = max(abs(x), abs(y))
        guard longest > 0 else { return nil }
        var best: (dx: Int, dy: Int, x: Double, y: Double)?
        for size in 1...limit {
            let dx = Int(x / longest * Double(size)), dy = Int(y / longest * Double(size))
            guard dx != 0 || dy != 0 else { continue }
            let moved = pixels(dx: dx, dy: dy)
            guard abs(moved.x) <= abs(x), abs(moved.y) <= abs(y) else { continue }
            if abs(moved.x) + abs(moved.y) > abs(best?.x ?? 0) + abs(best?.y ?? 0) { best = (dx, dy, moved.x, moved.y) }
        }
        return best
    }
}
