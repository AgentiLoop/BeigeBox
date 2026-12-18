import XCTest
@testable import BeigeBoxCore

/// Steering the guest pointer by watching its cursor, against a guest that accelerates each
/// report by its size the way Mac OS X 10.4's IOHIPointing ScaleAxes does (a gain that grows
/// with the long axis plus half the short one) and shows the movement only some polls later,
/// as IOHIDSystem posts it at the next vertical blank.
final class PointerSteeringTests: XCTestCase {
    private struct Guest {
        var x = 500.0, y = 400.0
        let width = 1024, height = 768
        let gain: (Int) -> Double
        /// Polls before a report's movement shows on the cursor.
        let lag: Int
        var pending: [(dx: Double, dy: Double, due: Int)] = []
        var poll = 0
        mutating func report(_ dx: Int, _ dy: Int) {
            let g = gain(PointerSteering.size(dx, dy))
            pending.append((Double(dx) * g, Double(dy) * g, poll + lag))
        }
        mutating func tick() {
            poll += 1
            while let p = pending.first, p.due <= poll {
                pending.removeFirst()
                x = min(Double(width - 1), max(0, x + p.dx))
                y = min(Double(height - 1), max(0, y + p.dy))
            }
        }
        var at: (x: Int, y: Int, width: Int, height: Int) { (Int(x), Int(y), width, height) }
    }

    /// Runs `polls` autopolls with the host asking for `move` pixels at the first one; returns
    /// how far the pointer went past the target along x at worst.
    @discardableResult
    private func steer(_ guest: inout Guest, _ steering: inout PointerSteering, move: (Int, Int), polls: Int) -> Int {
        var owed: (x: Int, y: Int) = move
        let target = guest.at.x + move.0
        var worst = 0
        for _ in 0..<polls {
            if let c = steering.next(at: guest.at, owed: &owed) { guest.report(c.dx, c.dy) }
            guest.tick()
            worst = max(worst, move.0 >= 0 ? guest.at.x - target : target - guest.at.x)
        }
        return worst
    }

    func testReachesTheHostMovementDespiteAccelerationAndLag() {
        for lag in 1...3 {
            var guest = Guest(gain: { 0.5 + Double($0) / 8 }, lag: lag) // 0.6 px a count at size 1, 8.4 at 63
            var steering = PointerSteering()
            for (dx, dy) in [(300, 0), (-120, 80), (7, -3), (-187, -77), (2, 1)] {
                let start = guest.at
                let overshoot = steer(&guest, &steering, move: (dx, dy), polls: 80)
                XCTAssertEqual(Double(guest.at.x - start.x), Double(dx), accuracy: 2, "x for \(dx),\(dy) lag \(lag)")
                XCTAssertEqual(Double(guest.at.y - start.y), Double(dy), accuracy: 2, "y for \(dx),\(dy) lag \(lag)")
                XCTAssertLessThanOrEqual(overshoot, 3, "overshoot for \(dx),\(dy) lag \(lag)")
            }
        }
    }

    func testReportsAreSpacedSoTigerDoesNotScaleThemByTime() {
        var steering = PointerSteering()
        var owed = (x: 1000, y: 0), sentAt: [Int] = []
        for poll in 0..<20 where steering.next(at: (500, 400, 1024, 768), owed: &owed) != nil { sentAt.append(poll) }
        XCTAssertFalse(sentAt.isEmpty)
        XCTAssertTrue(zip(sentAt, sentAt.dropFirst()).allSatisfy { $1 - $0 >= PointerSteering.spacing })
    }

    func testStopsSendingOnceThere() {
        var guest = Guest(gain: { _ in 1 }, lag: 1)
        var steering = PointerSteering()
        steer(&guest, &steering, move: (40, 10), polls: 30)
        XCTAssertEqual(guest.at.x, 540); XCTAssertEqual(guest.at.y, 410)
        var owed = (x: 0, y: 0)
        for _ in 0..<10 { XCTAssertNil(steering.next(at: guest.at, owed: &owed)) }
    }

    func testDropsWhatIsOwedPastTheScreenEdge() {
        var guest = Guest(gain: { _ in 1 }, lag: 1)
        var steering = PointerSteering()
        steer(&guest, &steering, move: (-2000, 0), polls: 120)
        XCTAssertEqual(guest.at.x, 0)
        // Coming back moves at once instead of first working off the 1,500 pixels beyond the edge.
        steer(&guest, &steering, move: (30, 0), polls: 30)
        XCTAssertEqual(guest.at.x, 30)
    }
}
