@testable import AppBundle
import Common
import XCTest

final class HiddenWindowPositionTest: XCTestCase {
    private let monitor = Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800)
    private let rightMonitor = Rect(topLeftX: 1000, topLeftY: 0, width: 2000, height: 1000)

    private func plan(_ corner: OptimalHideCorner, isZoom: Bool = false) -> HideInCornerPlan {
        HideInCornerPlan(corner: corner, monitorVisibleRect: monitor, monitorRects: [monitor, rightMonitor], isZoom: isZoom)
    }

    func testParkedTopLeft() {
        assertEquals(plan(.bottomRightCorner).parkedTopLeft(windowSize: nil), CGPoint(x: 999, y: 799))
        assertEquals(plan(.bottomRightCorner, isZoom: true).parkedTopLeft(windowSize: nil), CGPoint(x: 1000, y: 800))
        assertEquals(plan(.bottomLeftCorner).parkedTopLeft(windowSize: CGSize(width: 300, height: 200)), CGPoint(x: -299, y: 799))
        // Without the size, the bottom left corner can't be computed
        assertEquals(plan(.bottomLeftCorner).parkedTopLeft(windowSize: nil), CGPoint(x: 999, y: 799))
    }

    func testUnhiddenProportionalPositionIsRelativeToTheMonitorOfTheWindow() {
        let onFirst = Rect(topLeftX: 100, topLeftY: 200, width: 200, height: 100)
        assertEquals(plan(.bottomRightCorner).unhiddenProportionalPosition(windowRect: onFirst), CGPoint(x: 0.1, y: 0.25))
        let onSecond = Rect(topLeftX: 1500, topLeftY: 500, width: 200, height: 100)
        assertEquals(plan(.bottomRightCorner).unhiddenProportionalPosition(windowRect: onSecond), CGPoint(x: 0.25, y: 0.5))
    }

    func testWindowLeftInTheCornerComesBackCentered() {
        // A previous AeroSpace instance parked it
        let parked = Rect(topLeftX: 999, topLeftY: 799, width: 200, height: 100)
        let singleMonitor = HideInCornerPlan(corner: .bottomRightCorner, monitorVisibleRect: monitor, monitorRects: [monitor], isZoom: false)
        assertEquals(singleMonitor.unhiddenProportionalPosition(windowRect: parked), CGPoint(x: 0.4, y: 0.4375))
    }

    func testClampedTitleBarIsStillParked() {
        let parked = Rect(topLeftX: 999, topLeftY: 754, width: 200, height: 100)
        let single = HideInCornerPlan(corner: .bottomRightCorner, monitorVisibleRect: monitor, monitorRects: [monitor], isZoom: false)
        assertEquals(single.unhiddenProportionalPosition(windowRect: parked), CGPoint(x: 0.4, y: 0.4375))
    }

    func testDroppedRestoreIsRetriedButInFlightRestoreIsNot() {
        let position = HiddenWindowPosition(proportional: CGPoint(x: 0.2, y: 0.4))
        XCTAssertFalse(position.takeRestoreRetry())
        position.requestRestoreRetry()
        XCTAssertTrue(position.takeRestoreRetry())
        XCTAssertFalse(position.takeRestoreRetry())
        assertEquals(position.proportional, CGPoint(x: 0.2, y: 0.4))
    }

    func testUnhiddenFloatingTopLeftStaysInsideTheWorkspace() {
        assertEquals(unhiddenFloatingTopLeft(proportional: CGPoint(x: 0.1, y: 0.25), workspaceRect: monitor, windowSize: CGSize(width: 200, height: 100)), CGPoint(x: 100, y: 200))
        assertEquals(unhiddenFloatingTopLeft(proportional: CGPoint(x: 0.95, y: 0.95), workspaceRect: monitor, windowSize: CGSize(width: 200, height: 100)), CGPoint(x: 800, y: 700))
    }

    func testHiddenWindowPositionIsResolvedOnce() {
        let position = HiddenWindowPosition()
        assertEquals(position.proportional, nil)
        position.resolve(proportional: CGPoint(x: 0.5, y: 0.5), size: CGSize(width: 10, height: 20))
        assertEquals(position.proportional, CGPoint(x: 0.5, y: 0.5))
        assertEquals(position.size, CGSize(width: 10, height: 20))
        assertEquals(HiddenWindowPosition(proportional: CGPoint(x: 0.2, y: 0.3)).proportional, CGPoint(x: 0.2, y: 0.3))
    }

    func testIsFrameAlreadyApplied() {
        let p = CGPoint(x: 10, y: 20), s = CGSize(width: 300, height: 400)
        XCTAssertTrue(isFrameAlreadyApplied(topLeft: p, size: s, targetTopLeft: CGPoint(x: 10.3, y: 19.6), targetSize: s))
        XCTAssertFalse(isFrameAlreadyApplied(topLeft: p, size: s, targetTopLeft: CGPoint(x: 11, y: 20), targetSize: s))
        XCTAssertFalse(isFrameAlreadyApplied(topLeft: p, size: s, targetTopLeft: p, targetSize: CGSize(width: 301, height: 400)))
        // Only the requested parts are compared
        XCTAssertTrue(isFrameAlreadyApplied(topLeft: p, size: nil, targetTopLeft: p, targetSize: nil))
        // The app didn't answer: it can't be assumed in place
        XCTAssertFalse(isFrameAlreadyApplied(topLeft: nil, size: s, targetTopLeft: p, targetSize: s))
    }

    func testHiddenAgainBeforeComingBackKeepsThePreviousPosition() {
        let first = HiddenWindowPosition()
        first.resolve(proportional: CGPoint(x: 0.1, y: 0.25), size: CGSize(width: 200, height: 100))
        // macOS clamped the parked window: it's not exactly where it was asked to go
        first.markParked(at: CGPoint(x: 999, y: 754))
        let second = HiddenWindowPosition(previous: first)
        // The job that should have brought it back was cancelled: the window is still parked
        plan(.bottomRightCorner).resolve(second, windowRect: Rect(topLeftX: 999, topLeftY: 754, width: 200, height: 100))
        assertEquals(second.proportional, CGPoint(x: 0.1, y: 0.25))
        assertEquals(second.size, CGSize(width: 200, height: 100))
    }

    func testCancelledHidesInBetweenAreSkipped() {
        let first = HiddenWindowPosition()
        first.resolve(proportional: CGPoint(x: 0.1, y: 0.25), size: CGSize(width: 200, height: 100))
        first.markParked(at: CGPoint(x: 999, y: 754))
        let cancelled = HiddenWindowPosition(previous: first)
        let third = HiddenWindowPosition(previous: cancelled)
        XCTAssertTrue(third.resolvedPrevious === first)
        plan(.bottomRightCorner).resolve(third, windowRect: Rect(topLeftX: 999, topLeftY: 754, width: 200, height: 100))
        assertEquals(third.proportional, CGPoint(x: 0.1, y: 0.25))
        XCTAssertNil(third.resolvedPrevious) // Resolved records drop the chain
    }

    func testHiddenAgainAfterComingBackUsesTheNewPosition() {
        let first = HiddenWindowPosition()
        first.resolve(proportional: CGPoint(x: 0.1, y: 0.25), size: CGSize(width: 200, height: 100))
        first.markParked(at: CGPoint(x: 999, y: 754))
        let second = HiddenWindowPosition(previous: first)
        // It came back and the user moved it meanwhile
        plan(.bottomRightCorner).resolve(second, windowRect: Rect(topLeftX: 500, topLeftY: 400, width: 200, height: 100))
        assertEquals(second.proportional, CGPoint(x: 0.5, y: 0.5))
    }
}
