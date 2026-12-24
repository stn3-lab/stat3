import AppKit
import XCTest
@testable import Stat3Charts

/// The redesigned dial is one gauge language across every surface: a 270° clockwise sweep from
/// 7:30 through 12:00 to 4:30, leaving a 90° mouth centred on 6:00.
@MainActor
final class RingGeometryTests: XCTestCase {
    private func visualAngle(_ appKit: CGFloat, isFlipped: Bool) -> CGFloat { ChartsTestSupport.position(isFlipped ? 90 + appKit : 90 - appKit) }
    private func visualStart(offset: CGFloat, isFlipped: Bool) -> CGFloat { visualAngle(RingGeometry.arc(offset: offset, sweep: 0, isFlipped: isFlipped).start, isFlipped: isFlipped) }
    private func visualEnd(offset: CGFloat, sweep: CGFloat, isFlipped: Bool) -> CGFloat { visualAngle(RingGeometry.arc(offset: offset, sweep: sweep, isFlipped: isFlipped).end, isFlipped: isFlipped) }

    func testTheDialStartsAtSevenThirtyAndOpensAtSix() {
        XCTAssertEqual(RingGeometry.openBottomStart, 225, accuracy: 0.001)
        XCTAssertEqual(RingGeometry.openBottomSweep, 270, accuracy: 0.001)
        XCTAssertEqual(RingGeometry.capStyle, .round)
        XCTAssertEqual(RingGeometry.openBottomStart.truncatingRemainder(dividingBy: 360), 225, accuracy: 0.001)
        XCTAssertEqual(ChartsTestSupport.position(RingGeometry.openBottomStart + RingGeometry.openBottomSweep), 135, accuracy: 0.001)
    }

    func testAFullReadingEndsAtFourThirtyInBothOrientations() {
        for isFlipped in [false, true] {
            let label = isFlipped ? "flipped" : "unflipped"
            XCTAssertEqual(visualStart(offset: RingGeometry.openBottomStart, isFlipped: isFlipped), 225, accuracy: 0.01, "\(label): the arc begins at 7:30")
            XCTAssertEqual(visualEnd(offset: RingGeometry.openBottomStart, sweep: RingGeometry.openBottomSweep, isFlipped: isFlipped), 135, accuracy: 0.01, "\(label): a full reading ends at 4:30")
        }
    }

    func testAHalfReadingPassesTwelveAndEndsAtFourThirty() {
        for isFlipped in [false, true] {
            let label = isFlipped ? "flipped" : "unflipped", start = RingGeometry.openBottomStart, sweep = RingGeometry.sweep(fraction: 0.5)
            XCTAssertEqual(sweep, 135, accuracy: 0.001)
            XCTAssertEqual(visualEnd(offset: start, sweep: sweep, isFlipped: isFlipped), 0, accuracy: 0.01, "\(label): half a dial reaches 12:00")
            XCTAssertEqual(visualEnd(offset: start, sweep: RingGeometry.openBottomSweep, isFlipped: isFlipped), 135, accuracy: 0.01, "\(label): the end stays 4:30 whatever the reading")
        }
    }

    func testTheSweepIsClampedToTheDial() {
        for (fraction, expected) in [(0.0, 0.0), (-0.4, 0.0), (1.0, 270.0), (4.0, 270.0)] {
            XCTAssertEqual(RingGeometry.sweep(fraction: fraction), expected, accuracy: 0.001)
        }
        XCTAssertEqual(ChartsTestSupport.position(RingGeometry.openBottomStart + 2 * RingGeometry.sweep(fraction: 0.5)), 135, accuracy: 0.01)
    }

    func testSegmentsSummingPastOneStopAtFourThirty() {
        let sweeps = RingGeometry.segmentSweeps(for: [0.6, 0.6])
        XCTAssertEqual(sweeps.count, 2)
        XCTAssertEqual(sweeps[0].sweep, 162, accuracy: 0.001)
        XCTAssertEqual(sweeps[1].sweep, 108, accuracy: 0.001, "only the remaining 0.4 is drawn")
        XCTAssertEqual(ChartsTestSupport.position(sweeps[0].offset), 225, accuracy: 0.01)
        XCTAssertEqual(ChartsTestSupport.position(sweeps[1].offset + sweeps[1].sweep), 135, accuracy: 0.01, "the cumulative total ends at 4:30, never in the mouth")
        XCTAssertTrue(RingGeometry.segmentSweeps(for: [1, 0.5, 0.5]).count == 1, "nothing remains after a full dial")
    }

    private func arcGrid(fractions: [Double], isFlipped: Bool) throws -> ChartsTestSupport.PixelGrid {
        let probe = ChartsTestSupport.DrawingProbeView(frame: NSRect(x: 0, y: 0, width: 80, height: 80), isFlipped: isFlipped) { bounds, isFlipped in
            let centre = NSPoint(x: bounds.midX, y: bounds.midY), radius = min(bounds.width, bounds.height) / 2 - 6
            for item in RingGeometry.segmentSweeps(for: fractions) {
                let arc = NSBezierPath()
                RingGeometry.appendArc(to: arc, center: centre, radius: radius, offset: item.offset, sweep: item.sweep, isFlipped: isFlipped)
                arc.stroke(color: .systemRed, width: 6, cap: RingGeometry.capStyle)
            }
        }
        return try XCTUnwrap(ChartsTestSupport.rasterizeRGBA(probe))
    }

    func testOverflowingSegmentsPaintNothingInTheMouth() throws {
        XCTAssertEqual(inkInMouth(try arcGrid(fractions: [0.6, 0.6], isFlipped: false)), 0, "no segment may cross into the 6:00 mouth")
    }

    func testBothOrientationsPaintTheSameQuadrantsAndLeaveTheMouthEmpty() throws {
        let flippedGrid = try arcGrid(fractions: [1.0], isFlipped: true), unflippedGrid = try arcGrid(fractions: [1.0], isFlipped: false)
        let flipped = (quadrants: quadrants(flippedGrid), mouth: inkInMouth(flippedGrid))
        let unflipped = (quadrants: quadrants(unflippedGrid), mouth: inkInMouth(unflippedGrid))
        for (name, result) in [("flipped", flipped), ("unflipped", unflipped)] {
            XCTAssertGreaterThan(result.quadrants.top, 20)
            XCTAssertEqual(result.quadrants.left, result.quadrants.right, accuracy: max(4, result.quadrants.left / 15), "\(name): the two arms carry equal ink")
            XCTAssertGreaterThan(result.quadrants.bottom, 0, "\(name): both arms reach below the equator")
            XCTAssertEqual(result.mouth, 0, "the mouth stays empty")
        }
        XCTAssertEqual(flipped.quadrants.top, unflipped.quadrants.top, accuracy: max(6, flipped.quadrants.top / 12), "the two orientations paint the same picture")
    }

    private func inkInMouth(_ grid: ChartsTestSupport.PixelGrid) -> Int {
        let midX = CGFloat(grid.width) / 2, midY = CGFloat(grid.height) / 2, slope = tan(15 * CGFloat.pi / 180)
        return grid.countPixels(x: 0..<grid.width, y: 0..<grid.height) { x, y in
            let dy = CGFloat(y) - midY
            return dy > 2 && grid.isRed(x: x, y: y) && abs(CGFloat(x) - midX) < dy * slope
        }
    }

    private func quadrants(_ grid: ChartsTestSupport.PixelGrid) -> (top: Int, bottom: Int, left: Int, right: Int) {
        var top = 0, bottom = 0, left = 0, right = 0
        let midX = grid.width / 2, midY = grid.height / 2
        for y in 0..<grid.height {
            for x in 0..<grid.width where grid.isRed(x: x, y: y) {
                if y < midY { top += 1 } else { bottom += 1 }
                if x < midX { left += 1 } else { right += 1 }
            }
        }
        return (top, bottom, left, right)
    }
}
