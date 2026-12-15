@testable import AppBundle
import Common
import XCTest

@MainActor
final class WorkspaceRevealTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    func testBothTerminalsMustArriveBeforeParkingBrowser() async throws {
        let ws = focus.workspace
        let first = TestWindow.new(id: 1, parent: ws.rootTilingContainer)
        let second = TestWindow.new(id: 2, parent: ws.rootTilingContainer)
        try await ws.layoutWorkspace()
        let reveal = WorkspaceReveal(ws, monitor: mainMonitor)
        let left = try XCTUnwrap(first.lastAppliedLayoutPhysicalRect)
        var right = try XCTUnwrap(second.lastAppliedLayoutPhysicalRect)
        right.width -= 7 // terminal cell rounding
        let parked = Rect(topLeftX: 1919, topLeftY: 1052, width: 960, height: 1079)
        XCTAssertFalse(reveal.isReady { _ in nil })
        XCTAssertFalse(reveal.isReady { $0 == 1 ? left : parked })
        XCTAssertFalse(reveal.isReady { $0 == 1 ? parked : right })
        XCTAssertTrue(reveal.isReady { $0 == 1 ? left : right })
    }

    func testFullscreenAloneCoversTheOutgoingWorkspace() async throws {
        let ws = focus.workspace
        TestWindow.new(id: 1, parent: ws.rootTilingContainer)
        let browser = TestWindow.new(id: 2, parent: ws.rootTilingContainer)
        XCTAssertTrue(browser.focusWindow())
        browser.isFullscreen = true
        try await ws.layoutWorkspace()
        let reveal = WorkspaceReveal(ws, monitor: mainMonitor)
        XCTAssertFalse(reveal.isReady { $0 == 1 ? mainMonitor.rect : nil })
        XCTAssertTrue(reveal.isReady { $0 == 2 ? mainMonitor.rect : nil })
    }

    func testRefreshDoesNotResetHandoffAndSwitchBackCancelsIt() async throws {
        let ws = focus.workspace
        TestWindow.new(id: 1, parent: ws.rootTilingContainer)
        try await ws.layoutWorkspace()
        let point = mainMonitor.rect.topLeftCorner
        WorkspaceHandoff.update(mainMonitor, workspace: ws, restoring: true, corner: .bottomRightCorner)
        let handoff = try XCTUnwrap(WorkspaceHandoff.pending[point])
        WorkspaceHandoff.update(mainMonitor, workspace: ws, restoring: false, corner: .bottomRightCorner)
        XCTAssertTrue(WorkspaceHandoff.pending[point] === handoff)
        WorkspaceHandoff.update(mainMonitor, workspace: Workspace.get(byName: "other"), restoring: false, corner: .bottomRightCorner)
        XCTAssertNil(WorkspaceHandoff.pending[point])
        XCTAssertTrue(handoff.task?.isCancelled == true)
    }

    func testEmptyDestinationDoesNotDelayParking() {
        XCTAssertTrue(WorkspaceReveal(focus.workspace, monitor: mainMonitor).centers.isEmpty)
    }
}
