import AppKit
import Common

/// Where a window hidden in the corner comes back to (see MacWindow.hideInCorner).
///
/// A workspace switch must not wait for the apps of the windows that it hides: one slow app (a game busy rendering)
/// would hold the whole switch, and the windows of every other app, for as long as it takes to answer. So the window is
/// hidden by a single job on its app's AX thread that reads the window's frame, records it here and parks the window,
/// without a round trip through the main thread. The unhide job runs after it on the same thread and reads the record
/// there, so the main thread never has to wait for it either.
final class HiddenWindowPosition: AeroAny, @unchecked Sendable {
    private let lock = NSLock()
    private var _proportional: CGPoint?
    private var _size: CGSize?
    private var _parkedAt: CGPoint?
    private var _previous: HiddenWindowPosition?
    private var _needsRestoreRetry = false

    /// previous: the record of the previous time the window was hidden. If the window is hidden again before the job
    /// that brings it back ran (fast back and forth between workspaces), the jobs in between are cancelled and the
    /// window is still where the previous hiding job parked it: the previous record is where it comes back to
    init(proportional: CGPoint? = nil, previous: HiddenWindowPosition? = nil) {
        _proportional = proportional
        _previous = previous
    }

    /// Top left corner of the window inside the rect of its monitor, in fractions of the monitor size. nil while the
    /// hiding job hasn't read the window's frame (yet, or because the app didn't answer)
    var proportional: CGPoint? { lock.withLock { _proportional } }
    /// The size of the window when it was hidden
    var size: CGSize? { lock.withLock { _size } }
    /// Where the window actually is once parked. Not always where it was asked to go: macOS keeps a part of the window
    /// on screen (e.g. it clamps the y of a window in the bottom corner)
    var parkedAt: CGPoint? { lock.withLock { _parkedAt } }

    /// A refresh must not cancel an in-flight restore, but must reissue one dropped during AX cooldown.
    func requestRestoreRetry() { lock.withLock { _needsRestoreRetry = true } }
    func takeRestoreRetry() -> Bool {
        lock.withLock {
            defer { _needsRestoreRetry = false }
            return _needsRestoreRetry
        }
    }
    var needsRestoreRetry: Bool { lock.withLock { _needsRestoreRetry } }

    func resolve(proportional: CGPoint, size: CGSize) {
        lock.withLock {
            _proportional = proportional
            _size = size
            _previous = nil // Not needed anymore. Keeps the chain of records short
        }
    }

    func markParked(at topLeft: CGPoint) {
        lock.withLock { _parkedAt = topLeft }
    }

    /// The latest resolved record before this one
    var resolvedPrevious: HiddenWindowPosition? {
        var record = lock.withLock { _previous }
        while let current = record {
            if current.proportional != nil { return current }
            record = current.lock.withLock { current._previous }
        }
        return nil
    }
}

/// Everything the hiding job needs from the main thread
struct HideInCornerPlan: Sendable {
    let corner: OptimalHideCorner
    /// visibleRect of the monitor of the window's workspace
    let monitorVisibleRect: Rect
    /// Rects of all monitors, to find the monitor the window is on (see CGPoint.monitorApproximation)
    let monitorRects: [Rect]
    let isZoom: Bool
}

extension HideInCornerPlan {
    /// The top left corner of the parked window. Without the window size, the bottom left corner can't be computed
    func parkedTopLeft(windowSize: CGSize?) -> CGPoint {
        switch corner {
            case .bottomLeftCorner:
                if let windowSize {
                    // Zoom will jump off if you do one pixel offset https://github.com/nikitabobko/AeroSpace/issues/527
                    let onePixelOffset = isZoom ? .zero : CGPoint(x: 1, y: -1)
                    return monitorVisibleRect.bottomLeftCorner + onePixelOffset + CGPoint(x: -windowSize.width, y: 0)
                }
                fallthrough
            case .bottomRightCorner:
                let onePixelOffset = isZoom ? .zero : CGPoint(x: 1, y: 1)
                return monitorVisibleRect.bottomRightCorner - onePixelOffset
        }
    }

    /// Resolves the record of a window that is at windowRect now
    func resolve(_ position: HiddenWindowPosition, windowRect: Rect) {
        if let previous = position.resolvedPrevious, let proportional = previous.proportional,
           previous.parkedAt.map({ isSamePoint($0, windowRect.topLeftCorner) }) == true
        {
            // The window never came back from the previous time it was hidden
            position.resolve(proportional: proportional, size: previous.size ?? windowRect.size)
        } else {
            position.resolve(proportional: unhiddenProportionalPosition(windowRect: windowRect), size: windowRect.size)
        }
    }

    /// The position to come back to, for a window that is at windowRect now
    func unhiddenProportionalPosition(windowRect: Rect) -> CGPoint {
        let center = windowRect.center
        let monitorRect = monitorRects.min(by: { center.distance(toOuterFrame: $0) < center.distance(toOuterFrame: $1) })
            ?? monitorVisibleRect
        // A previous AeroSpace instance might have left the window in the corner (restart, crash).
        // The corner is not where the window should come back to
        let absolutePoint = isParkedInCorner(windowRect)
            ? CGPoint(x: (monitorRect.width - windowRect.width) / 2, y: (monitorRect.height - windowRect.height) / 2)
            : windowRect.topLeftCorner - monitorRect.topLeftCorner
        return CGPoint(x: absolutePoint.x / monitorRect.width, y: absolutePoint.y / monitorRect.height)
    }

    private func isParkedInCorner(_ windowRect: Rect) -> Bool {
        let parkedPositions = [
            monitorVisibleRect.bottomRightCorner - CGPoint(x: 1, y: 1),
            monitorVisibleRect.bottomLeftCorner + CGPoint(x: 1 - windowRect.width, y: -1),
        ]
        // AppKit clamps the title bar vertically (Chrome leaves ~40 points, Steam only one).
        return parkedPositions.contains {
            abs($0.x - windowRect.minX) <= 2 && abs($0.y - windowRect.minY) <= 64
        }
    }
}

/// The top left corner of a floating window that comes back from the corner to the monitor of workspaceRect
func unhiddenFloatingTopLeft(proportional: CGPoint, workspaceRect: Rect, windowSize: CGSize?) -> CGPoint {
    var newX = workspaceRect.topLeftX + workspaceRect.width * proportional.x
    var newY = workspaceRect.topLeftY + workspaceRect.height * proportional.y
    // todo we probably should replace lastFloatingSize with proper floating window sizing
    // https://github.com/nikitabobko/AeroSpace/issues/1519
    let windowWidth = windowSize?.width ?? 0
    let windowHeight = windowSize?.height ?? 0
    newX = newX.coerce(in: workspaceRect.minX ... max(workspaceRect.minX, workspaceRect.maxX - windowWidth))
    newY = newY.coerce(in: workspaceRect.minY ... max(workspaceRect.minY, workspaceRect.maxY - windowHeight))
    return CGPoint(x: newX, y: newY)
}

/// Whether a window at (topLeft, size) needs no frame change to get to (targetTopLeft, targetSize). nil target parts
/// are not changed. Half a pixel of tolerance: AX reports whole points, the layout computes fractions
func isFrameAlreadyApplied(topLeft: CGPoint?, size: CGSize?, targetTopLeft: CGPoint?, targetSize: CGSize?) -> Bool {
    if let targetTopLeft {
        guard let topLeft, abs(topLeft.x - targetTopLeft.x) < 0.5, abs(topLeft.y - targetTopLeft.y) < 0.5 else { return false }
    }
    if let targetSize {
        guard let size, abs(size.width - targetSize.width) < 0.5, abs(size.height - targetSize.height) < 0.5 else { return false }
    }
    return true
}

func isSamePoint(_ a: CGPoint, _ b: CGPoint) -> Bool {
    abs(a.x - b.x) < 0.5 && abs(a.y - b.y) < 0.5
}
