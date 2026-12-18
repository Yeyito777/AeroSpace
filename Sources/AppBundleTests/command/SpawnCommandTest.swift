@testable import AppBundle
import Common
import Foundation
import XCTest

@MainActor
final class SpawnCommandTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    func testParse() {
        let args = SpawnCmdArgs(rawArgs: []).copy(\.workspace, .parse("bg").getOrDie())
        testParseSingleCommandSucc("spawn --workspace bg -- app --flag x", args.copy(\.command, ["app", "--flag", "x"]))
        testParseSingleCommandSucc("spawn --workspace bg --pid 42", args.copy(\.pid, 42))
        assertEquals(parseCommand("spawn -- app").errorOrNil, "Mandatory option is not specified (--workspace)")
        assertEquals(
            parseCommand("spawn --workspace bg").errorOrNil,
            "Either '-- <command>' or '--pid <pid>' must be specified, but not both",
        )
        assertEquals(
            parseCommand("spawn --workspace bg --pid 42 -- app").errorOrNil,
            "Either '-- <command>' or '--pid <pid>' must be specified, but not both",
        )
        assertEquals(parseCommand("spawn --workspace bg app").errorOrNil, "ERROR: Expected: --. Got: 'app'\nERROR: Unknown argument 'app'")
        assertEquals(parseCommand("spawn --workspace bg --").errorOrNil, "ERROR: '--' must be followed by '<command>'")
    }

    func testWorkspaceSwitchHandsOffOnlyTheSelectedSpawnTree() throws {
        let child = Process()
        child.executableURL = URL(filePath: "/bin/sleep")
        child.arguments = ["10"]
        try child.run()
        defer { child.terminate() }

        let current = Workspace.get(byName: "spawn-start")
        let background = Workspace.get(byName: "bg")
        let focused = TestWindow.new(id: 9311, parent: current.rootTilingContainer)
        XCTAssertTrue(focused.focusWindow())
        let other = TestWindow.new(id: 9312, parent: background.rootTilingContainer)
        let helper = Window(
            id: 9313, TestApp(pid: child.processIdentifier), lastFloatingSize: nil,
            parent: background.rootTilingContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST,
        )
        helper.markAsMostRecentChild()
        XCTAssertNil(backgroundSpawnWorkspaceName(pid: helper.app.pid))
        XCTAssertTrue(registerSpawnedProcess(pid: getpid(), workspaceName: background.name))
        XCTAssertTrue(registerSpawnedProcess(pid: other.app.pid, workspaceName: background.name))
        assertEquals(backgroundSpawnWorkspaceName(pid: helper.app.pid), background.name)
        XCTAssertNil(backgroundSpawnWorkspaceName(pid: 1))

        noteNativeAppActivation(appPid: getpid())
        assertEquals(TestApp.shared.focusedWindow, focused)
        updateFocusCache(helper) // Activating itself doesn't count
        assertEquals(focus.windowOrNil, focused)
        assertEquals(backgroundSpawnWorkspaceName(pid: getpid()), background.name)

        XCTAssertTrue(background.focusWorkspace())
        assertEquals(focus.windowOrNil, helper)
        XCTAssertNil(backgroundSpawnWorkspaceName(pid: getpid()))
        XCTAssertNil(backgroundSpawnWorkspaceName(pid: helper.app.pid))
        assertEquals(backgroundSpawnWorkspaceName(pid: other.app.pid), background.name)
        assertEquals(spawnWorkspaceForNewWindow(pid: helper.app.pid), background)

        XCTAssertTrue(current.focusWorkspace()) // No intervening native refresh to clear the original decline
        TestApp.shared.focusedWindow = nil
        noteNativeAppActivation(appPid: getpid())
        XCTAssertNil(TestApp.shared.focusedWindow) // Don't reclaim focus from the parent either
        updateFocusCache(helper) // A subsequent native switch to the helper is accepted
        assertEquals(focus.windowOrNil, helper)
    }

    func testNativeFocusDoesNotHandOffButExplicitFocusOfSameWindowDoes() async {
        let workspace = focus.workspace
        let spawned = TestWindow.new(id: 9321, parent: workspace.rootTilingContainer)
        XCTAssertTrue(registerSpawnedProcess(pid: spawned.app.pid, workspaceName: workspace.name))
        updateFocusCache(spawned)
        assertEquals(focus.windowOrNil, spawned)
        assertEquals(backgroundSpawnWorkspaceName(pid: spawned.app.pid), workspace.name)

        let result = await parseCommand("focus --window-id 9321").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        XCTAssertNil(backgroundSpawnWorkspaceName(pid: spawned.app.pid))
        XCTAssertTrue(registerSpawnedProcess(pid: spawned.app.pid, workspaceName: workspace.name))
        assertEquals(backgroundSpawnWorkspaceName(pid: spawned.app.pid), workspace.name)
    }

    func testDeadProcess() async throws {
        let child = Process()
        child.executableURL = URL(filePath: "/usr/bin/true")
        try child.run()
        child.waitUntilExit()
        let result = await parseCommand("spawn --workspace bg --pid \(child.processIdentifier)").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 2)
        assertEquals(result.stderr, ["No process with pid \(child.processIdentifier)"])
    }

    func testServerDoesNotRunCommands() async {
        let result = await parseCommand("spawn --workspace bg -- app").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 2)
    }

    func testSpawnedProcessDoesNotTakeTheFocusToItsWorkspace() {
        let current = Workspace.get(byName: "spawn-current")
        let background = Workspace.get(byName: "spawn-background")
        let focused = TestWindow.new(id: 9301, parent: current.rootTilingContainer)
        _ = focused.focusWindow()
        let spawned = TestWindow.new(id: 9302, parent: background.rootTilingContainer)
        XCTAssertTrue(registerSpawnedProcess(pid: spawned.app.pid, workspaceName: background.name))

        updateFocusCache(spawned) // The spawned app activated itself

        assertEquals(focus.workspace, current)
        assertEquals(focus.windowOrNil, focused)
    }
}
