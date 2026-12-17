@testable import AppBundle
import Common
import XCTest

@MainActor
final class FloatingLayoutTest: XCTestCase {
    private let original = Rect(topLeftX: 100, topLeftY: 120, width: 320, height: 240)

    override func setUp() async throws {
        setUpWorkspacesForTests()
        config.horizontalTilingOnly = true
    }

    private func runCommand(_ cmd: String) async {
        let result = await parseCommand(cmd).cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0, additionalMsg: cmd)
    }

    func testFullscreenSurvivesRefreshAndRestoresOnlyOnce() async throws {
        let ws = focus.workspace
        let w = TestWindow.new(id: 1, parent: ws.floatingWindowsContainer, rect: original)
        XCTAssertTrue(w.focusWindow())
        await runCommand("fullscreen")
        try await ws.layoutWorkspace()
        try await ws.layoutWorkspace()
        XCTAssertTrue(w.isFullscreen)
        assertEquals(try await w.getAxSize(.nonCancellable), mainMonitor.visibleRectPaddedByOuterGaps.size)
        await runCommand("fullscreen")
        try await ws.layoutWorkspace()
        XCTAssertFalse(w.isFullscreen)
        assertEquals(try await w.getAxRect(.nonCancellable)?.topLeftCorner, original.topLeftCorner)
        assertEquals(try await w.getAxSize(.nonCancellable), original.size)
        try await ws.layoutWorkspace()
        assertEquals(w.frameWrites, 3)
    }

    func testTileAndFloatRestoresBothPositionAndSize() async throws {
        let ws = focus.workspace
        let w = TestWindow.new(id: 1, parent: ws.floatingWindowsContainer, rect: original)
        XCTAssertTrue(w.focusWindow())
        await runCommand("fullscreen")
        try await ws.layoutWorkspace()
        await runCommand("layout tiling")
        try await ws.layoutWorkspace()
        XCTAssertFalse(w.isFullscreen)
        await runCommand("layout floating")
        try await ws.layoutWorkspace()
        assertEquals(try await w.getAxRect(.nonCancellable)?.topLeftCorner, original.topLeftCorner)
        assertEquals(try await w.getAxSize(.nonCancellable), original.size)
    }

    func testRestartWhileFullscreen() async throws {
        let ws = focus.workspace
        let w = TestWindow.new(id: 1, parent: ws.floatingWindowsContainer, rect: original)
        XCTAssertTrue(w.focusWindow())
        await runCommand("fullscreen --no-outer-gaps")
        try await ws.layoutWorkspace()
        let world = try XCTUnwrap(PersistentWorld.decode(PersistentWorld.encode(.capture())))
        w.isFullscreen = false
        w.floatingRestoreFrame = nil
        try await applyWindowPlacement(w, XCTUnwrap(world.placements[1]))
        XCTAssertTrue(w.isFullscreen && w.noOuterGapsInFullscreen)
        await runCommand("fullscreen off")
        try await ws.layoutWorkspace()
        assertEquals(try await w.getAxRect(.nonCancellable)?.topLeftCorner, original.topLeftCorner)
        assertEquals(try await w.getAxSize(.nonCancellable), original.size)
    }

    func testNativeFullscreenCanChangeTagsWithoutBecomingATile() async throws {
        let ws = focus.workspace
        let w = TestWindow.new(id: 1, parent: ws.floatingWindowsContainer, rect: original)
        XCTAssertTrue(w.focusWindow())
        w.isMacosFullscreenForTest = true
        try await normalizeLayoutReason()
        await runCommand("move-node-to-workspace other")
        let other = Workspace.get(byName: "other")
        try await normalizeLayoutReason()
        try await other.layoutWorkspace()
        XCTAssertTrue(w.parent === other.macOsNativeFullscreenWindowsContainer)
        assertEquals(w.frameWrites, 0)
        w.isMacosFullscreenForTest = false
        try await normalizeLayoutReason()
        XCTAssertTrue(w.parent === other.floatingWindowsContainer)
        assertEquals(w.layoutReason, .standard)
    }

    func testNativeFullscreenRestoresOriginalColumn() async throws {
        let root = focus.workspace.rootTilingContainer
        let w = TestWindow.new(id: 1, parent: root)
        TestWindow.new(id: 2, parent: root)
        TestWindow.new(id: 3, parent: root)
        w.isMacosFullscreenForTest = true
        try await normalizeLayoutReason()
        w.isMacosFullscreenForTest = false
        try await normalizeLayoutReason()
        assertEquals(root.allLeafWindowsRecursive.map(\.windowId), [1, 2, 3])
    }

    func testLayoutByIDDuringNativeFullscreenChangesOnlyReturnLayout() async throws {
        let ws = focus.workspace
        let other = TestWindow.new(id: 1, parent: ws.rootTilingContainer)
        let w = TestWindow.new(id: 2, parent: ws.floatingWindowsContainer, rect: original)
        XCTAssertTrue(other.focusWindow())
        w.isMacosFullscreenForTest = true
        try await normalizeLayoutReason()
        await runCommand("layout --window-id 2 tiling")
        try await normalizeLayoutReason()
        XCTAssertTrue(w.parent === ws.macOsNativeFullscreenWindowsContainer)
        assertEquals(FrozenWindow(w).macosPrevParentKind, .tilingContainer)
        assertEquals(w.frameWrites, 0)
        assertEquals(focus.windowOrNil, other)
        w.isMacosFullscreenForTest = false
        try await normalizeLayoutReason()
        XCTAssertTrue(w.parent === ws.rootTilingContainer)
    }

    func testFocusedToggleInNativeFullscreenDoesNotChangeSiblings() async throws {
        let ws = focus.workspace
        let w = TestWindow.new(id: 1, parent: ws.rootTilingContainer)
        let sibling = TestWindow.new(id: 2, parent: ws.rootTilingContainer)
        XCTAssertTrue(w.focusWindow())
        w.isMacosFullscreenForTest = true
        try await normalizeLayoutReason()
        await runCommand("layout floating tiling")
        assertEquals(w.layoutReason, .macos(prevParentKind: .floatingWindowsContainer))
        await runCommand("layout floating tiling")
        assertEquals(w.layoutReason, .macos(prevParentKind: .tilingContainer))
        await runCommand("layout floating tiling")
        assertEquals(w.frameWrites, 0)
        w.isMacosFullscreenForTest = false
        try await normalizeLayoutReason()
        XCTAssertTrue(w.isFloating)
        XCTAssertTrue(sibling.parent === ws.rootTilingContainer)
        assertEquals(focus.windowOrNil, w)
    }

    func testStackedFloatsHaveStableKeyboardOrderWithoutNativeSpaces() async throws {
        let ws = focus.workspace
        let floats = (1 ... 4).map { TestWindow.new(id: UInt32($0), parent: ws.floatingWindowsContainer, rect: original) }
        floats[3].isMacosFullscreenForTest = true
        try await normalizeLayoutReason()
        XCTAssertTrue(floats[0].focusWindow())
        for id: UInt32 in [2, 3, 3] {
            await runCommand("focus right")
            assertEquals(focus.windowOrNil?.windowId, id)
        }
        await runCommand("focus left")
        assertEquals(focus.windowOrNil?.windowId, 2)
        await runCommand("focus --dfs-index 3")
        assertEquals(focus.windowOrNil, floats[3])
        assertEquals(ws.floatingWindows.map(\.windowId), [1, 2, 3])
        XCTAssertTrue(ws.rootTilingContainer.children.isEmpty)
    }

    func testLeftAndRightStayOnDesktopAndCommaSwitchesNativeSpace() async throws {
        let root = focus.workspace.rootTilingContainer
        let left = TestWindow.new(id: 1, parent: root)
        let right = TestWindow.new(id: 2, parent: root)
        let native = TestWindow.new(id: 3, parent: root)
        native.isMacosFullscreenForTest = true
        try await normalizeLayoutReason()
        XCTAssertTrue(left.focusWindow())
        await runCommand("focus right")
        await runCommand("focus right")
        assertEquals(focus.windowOrNil, right)
        let comma = "focus-monitor --wrap-around --fullscreen-if-single next"
        await runCommand(comma)
        assertEquals(focus.windowOrNil, native)
        await runCommand("focus left")
        assertEquals(focus.windowOrNil, native)
        await runCommand(comma)
        assertEquals(focus.windowOrNil, right)
        await runCommand("focus left")
        assertEquals(focus.windowOrNil, left)
        await runCommand("focus --wrap-around left")
        assertEquals(focus.windowOrNil, right)
    }

    func testFirstDetectionDoesNotWriteStaleInitialSize() async {
        let w = TestWindow.new(id: 1, parent: focus.workspace.rootTilingContainer, rect: original)
        w.lastFloatingSize = CGSize(width: 10, height: 10)
        XCTAssertTrue(w.focusWindow())
        await runCommand("layout floating")
        XCTAssertTrue(w.isFloating)
        assertEquals(w.frameWrites, 0)
    }

    func testClosingLastTileReturnsToMostRecentFloat() {
        let ws = focus.workspace
        TestWindow.new(id: 1, parent: ws.floatingWindowsContainer)
        let recent = TestWindow.new(id: 2, parent: ws.floatingWindowsContainer)
        let tile = TestWindow.new(id: 3, parent: ws.rootTilingContainer)
        XCTAssertTrue(recent.focusWindow())
        XCTAssertTrue(tile.focusWindow())
        tile.closeAxWindow()
        assertEquals(ws.toLiveFocus().windowOrNil, recent)
        assertEquals(FrozenWorkspace(ws).mostRecentWindowId, recent.windowId)
    }
}
