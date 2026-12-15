@testable import AppBundle
import Common
import XCTest

@MainActor
final class FocusMonitorCommandTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    private func pressComma() async {
        let cmd = parseCommand("focus-monitor --wrap-around --fullscreen-if-single next").cmdOrDie
        let result = await cmd.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
    }

    func testSingleMonitorReturnsToMostRecentWindowOnEachSide() async throws {
        let ws = focus.workspace
        let tile = TestWindow.new(id: 1, parent: ws.rootTilingContainer)
        let floating = TestWindow.new(id: 2, parent: ws.floatingWindowsContainer)
        let native = TestWindow.new(id: 3, parent: ws.rootTilingContainer)
        let second = TestWindow.new(id: 4, parent: ws.rootTilingContainer)
        native.isMacosFullscreenForTest = true
        second.isMacosFullscreenForTest = true
        try await normalizeLayoutReason()
        XCTAssertTrue(native.focusWindow())
        XCTAssertTrue(floating.focusWindow())
        await pressComma()
        assertEquals(focus.windowOrNil, native)
        await pressComma()
        assertEquals(focus.windowOrNil, floating)
        XCTAssertTrue(tile.focusWindow())
        XCTAssertTrue(second.focusWindow())
        await pressComma()
        assertEquals(focus.windowOrNil, tile)
        await pressComma()
        assertEquals(focus.windowOrNil, second)
        XCTAssertTrue(native.parent === ws.macOsNativeFullscreenWindowsContainer)
        XCTAssertTrue(second.parent === ws.macOsNativeFullscreenWindowsContainer)
        assertEquals(native.frameWrites + second.frameWrites, 0)
    }

    func testSingleMonitorToggleIsLocalAndOptIn() async throws {
        let tile = TestWindow.new(id: 1, parent: focus.workspace.rootTilingContainer)
        let other = TestWindow.new(id: 2, parent: Workspace.get(byName: "other").rootTilingContainer)
        other.isMacosFullscreenForTest = true
        try await normalizeLayoutReason()
        XCTAssertTrue(tile.focusWindow())
        await parseCommand("focus-monitor --wrap-around next").cmdOrDie.run(.defaultEnv, .emptyStdin)
        XCTAssertFalse(tile.isFullscreen)
        await pressComma()
        XCTAssertTrue(tile.isFullscreen && tile.noOuterGapsInFullscreen)
        await pressComma()
        XCTAssertFalse(tile.isFullscreen)
        assertEquals(focus.windowOrNil, tile)
    }

    func testSingleMonitorDoesNotExitLoneNativeSpace() async throws {
        let native = TestWindow.new(id: 1, parent: focus.workspace.rootTilingContainer)
        native.isMacosFullscreenForTest = true
        try await normalizeLayoutReason()
        XCTAssertTrue(native.focusWindow())
        await pressComma()
        assertEquals(focus.windowOrNil, native)
        XCTAssertTrue(native.parent is MacosFullscreenWindowsContainer)
        XCTAssertFalse(native.isFullscreen)
    }

    func testParse() {
        assertEquals(parseFocusMonitorTarget("focus-monitor next"), .relative(.next))
        assertEquals(parseFocusMonitorTarget("focus-monitor left"), .direction(.left))
        assertEquals(parseFocusMonitorTarget("focus-monitor main"), .patterns([.main]))
        assertEquals(parseCommand("focus-monitor --wrap-around main").errorOrNil, "--wrap-around is incompatible with <monitor-pattern> argument")
        assertEquals(parseCommand("focus-monitor --fullscreen-if-single next").errorOrNil, "--fullscreen-if-single requires --wrap-around")
    }

    func testParseDashDash() {
        assertEquals(parseFocusMonitorTarget("focus-monitor -- next"), .patterns([.pattern("next")!]))
        assertEquals(parseFocusMonitorTarget("focus-monitor -- main 2"), .patterns([.main, .sequenceNumber(2)]))
        assertEquals(parseCommand("focus-monitor --").errorOrNil, "ERROR: Argument \'(left|down|up|right|next|prev|<monitor-pattern>)\' is mandatory")
    }
}

@MainActor
private func parseFocusMonitorTarget(_ raw: String) -> MonitorTarget? {
    guard case .cmd(.cmd(let cmd)) = parseCommand(raw),
          let args = cmd.args as? FocusMonitorCmdArgs
    else { return nil }
    return args.target.val
}
