import XCTest
@testable import BeigeBoxCore

/// Steering the guest pointer by watching its cursor, against a guest that accelerates each
/// report by its size the way Mac OS X 10.4's IOHIPointing ScaleAxes does (a gain that grows
/// with the long axis plus half the short one, fractions carried).
final class PointerSteeringTests: XCTestCase {
    private struct Guest {
        var x = 500.0, y = 400.0
        let width = 1024, height = 768
        let gain: (Int) -> Double
        mutating func report(_ dx: Int, _ dy: Int) {
            let g = gain(PointerSteering.size(dx, dy))
            x = min(Double(width - 1), max(0, x + Double(dx) * g))
            y = min(Double(height - 1), max(0, y + Double(dy) * g))
        }
        var at: (x: Int, y: Int, width: Int, height: Int) { (Int(x), Int(y), width, height) }
    }

    /// Runs `polls` autopolls with the host asking for `move` pixels at the first one.
    private func steer(_ guest: inout Guest, _ steering: inout PointerSteering, move: (Int, Int), polls: Int) -> [(Int, Int)] {
        var owed: (x: Int, y: Int) = move, reports: [(Int, Int)] = []
        for _ in 0..<polls {
            if let c = steering.next(at: guest.at, owed: &owed) { guest.report(c.dx, c.dy); reports.append((c.dx, c.dy)) }
        }
        return reports
    }

    func testReachesTheHostMovementDespiteStrongAcceleration() {
        var guest = Guest(gain: { 0.5 + Double($0) / 8 }) // 0.6 px a count at size 1, 8.4 at 63
        var steering = PointerSteering()
        for (dx, dy) in [(300, 0), (-120, 80), (7, -3), (-187, -77)] {
            let start = guest.at
            _ = steer(&guest, &steering, move: (dx, dy), polls: 40)
            XCTAssertEqual(Double(guest.at.x - start.x), Double(dx), accuracy: 2, "x for \(dx),\(dy)")
            XCTAssertEqual(Double(guest.at.y - start.y), Double(dy), accuracy: 2, "y for \(dx),\(dy)")
        }
    }

    func testStopsSendingOnceThere() {
        var guest = Guest(gain: { _ in 1 })
        var steering = PointerSteering()
        _ = steer(&guest, &steering, move: (40, 10), polls: 10)
        XCTAssertEqual(guest.at.x, 540); XCTAssertEqual(guest.at.y, 410)
        XCTAssertTrue(steer(&guest, &steering, move: (0, 0), polls: 10).isEmpty)
    }

    func testDropsWhatIsOwedPastTheScreenEdge() {
        var guest = Guest(gain: { _ in 1 })
        var steering = PointerSteering()
        _ = steer(&guest, &steering, move: (-2000, 0), polls: 60)
        XCTAssertEqual(guest.at.x, 0)
        // Coming back moves at once instead of first working off the 1,500 pixels beyond the edge.
        _ = steer(&guest, &steering, move: (30, 0), polls: 10)
        XCTAssertEqual(guest.at.x, 30)
    }
}
