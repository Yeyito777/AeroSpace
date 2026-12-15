import AppKit
import Common

final class MacWindow: Window {
    let macApp: MacApp
    /// Order of registration. See isDeadAfterWindowsSnapshot
    let registrationIndex: UInt64
    /// Not nil while the window is hidden in the corner
    private var hiddenPosition: HiddenWindowPosition?
    /// See HiddenWindowPosition.previous
    private var lastUnhiddenPosition: HiddenWindowPosition?
    /// The frame of the last setAxFrame. nil once the window was moved by other means (hidden)
    private var lastRequestedFrame: RequestedFrame?

    @MainActor
    private init(_ id: UInt32, _ actor: MacApp, lastFloatingSize: CGSize?, parent: NonLeafTreeNodeObject, adaptiveWeight: CGFloat, index: Int) {
        self.macApp = actor
        self.registrationIndex = MacWindow.registrationCount
        MacWindow.registrationCount += 1
        super.init(id: id, actor, lastFloatingSize: lastFloatingSize, parent: parent, adaptiveWeight: adaptiveWeight, index: index)
    }

    @MainActor static var allWindowsMap: [UInt32: MacWindow] = [:]
    @MainActor static var allWindows: [MacWindow] { Array(allWindowsMap.values) }
    @MainActor private(set) static var registrationCount: UInt64 = 0

    @MainActor
    @discardableResult
    static func getOrRegister(windowId: UInt32, macApp: MacApp, prefetched: NewWindowDescription? = nil) async throws -> MacWindow {
        if let existing = allWindowsMap[windowId] { return existing }
        let rect = if let prefetched { prefetched.rect } else { try await macApp.getAxRect(windowId, .cancellable) }
        markWindowDetection("\(windowId) rect")
        // The window was managed by the previous AeroSpace instance. See persistentWorld.swift
        let placement = pendingWindowPlacement(windowId: windowId, app: macApp)
        let data = try await unbindAndGetBindingDataForNewWindow(
            windowId,
            macApp,
            placement.map { Workspace.get(byName: $0.workspace) }
                ?? spawnWorkspaceForNewWindow(pid: macApp.pid)
                ?? (isStartup
                    ? (rect?.center.monitorApproximation ?? mainMonitor).activeWorkspace
                    : focus.workspace),
            window: nil,
            .cancellable,
            prefetchedType: prefetched?.type,
        )

        // atomic synchronous section
        if let existing = allWindowsMap[windowId] { return existing }
        let window = MacWindow(windowId, macApp, lastFloatingSize: rect?.size, parent: data.parent, adaptiveWeight: data.adaptiveWeight, index: data.index)
        allWindowsMap[windowId] = window
        markWindowDetection("classified")

        try await debugWindowsIfRecording(window, .cancellable)
        if let placement {
            // Not a new window. Don't run on-window-detected callbacks, they would move it from where it was
            try await applyWindowPlacement(window, placement)
        } else if try await !restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window) {
            await tryOnWindowDetected(window)
        }
        markWindowDetection("detected")
        return window
    }

    // var description: String {
    //     let description = [
    //         ("title", title),
    //         ("role", axWindow.get(Ax.roleAttr)),
    //         ("subrole", axWindow.get(Ax.subroleAttr)),
    //         ("identifier", axWindow.get(Ax.identifierAttr)),
    //         ("modal", axWindow.get(Ax.modalAttr).map { String($0) } ?? ""),
    //         ("windowId", String(windowId)),
    //     ].map { "\($0.0): '\(String(describing: $0.1))'" }.joined(separator: ", ")
    //     return "Window(\(description))"
    // }

    func isWindowHeuristic(_ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> Bool { // todo cache
        try await macApp.isWindowHeuristic(windowId, windowLevel, cm)
    }

    @MainActor func isDialogHeuristic(_ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> Bool { // todo cache
        try await macApp.isDialogHeuristic(windowId, windowLevel, cm)
    }

    func dumpAxInfo(_ cm: CancellationMode) async throws -> [String: Json] {
        try await macApp.dumpWindowAxInfo(windowId: windowId, cm)
    }

    func setNativeFullscreen(_ value: Bool) {
        macApp.setNativeFullscreen(windowId, value)
    }

    func setNativeMinimized(_ value: Bool) {
        macApp.setNativeMinimized(windowId, value)
    }

    // skipClosedWindowsCache: the window was closed on purpose, the closed windows cache must neither be updated nor
    //                        bring the window back. If you are unsure, it's better to pass `false`
    @MainActor
    func garbageCollect(skipClosedWindowsCache: Bool) {
        if MacWindow.allWindowsMap.removeValue(forKey: windowId) == nil {
            return
        }
        if skipClosedWindowsCache {
            forgetClosedWindowInClosedWindowsCache(windowId)
        } else {
            cacheClosedWindowIfNeeded()
        }
        let parent = unbindFromParent().parent
        let deadWindowWorkspace = parent.nodeWorkspace
        let focus = focus
        FocusTrace.log("collected window \(windowId) of \(app.name ?? "?") pid \(app.pid) on ws \(deadWindowWorkspace?.name ?? "-"), focus \(focus.traceDescription)")
        if let deadWindowWorkspace, deadWindowWorkspace == focus.workspace ||
            wasLeftByFollowingNativeFocusRecently(deadWindowWorkspace)
        {
            protectFocusAfterWindowClose(workspaceName: deadWindowWorkspace.name)
            switch parent.cases {
                case .tilingContainer, .floatingWindowsContainer, .macosHiddenAppsWindowsContainer, .macosFullscreenWindowsContainer:
                    let deadWindowFocus = deadWindowWorkspace.toLiveFocus()
                    _ = setFocus(to: deadWindowFocus)
                    if let window = deadWindowFocus.windowOrNil {
                        // Guard against "Apple Reminders popup" bug: https://github.com/nikitabobko/AeroSpace/issues/201
                        if window.app.pid != app.pid {
                            // Force focus to fix macOS annoyance with focused apps without windows.
                            //   https://github.com/nikitabobko/AeroSpace/issues/65
                            window.nativeFocus()
                        }
                    } else if shouldHoldNativeFocusForEmptyWorkspace(
                        frontmostAppPid: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                        isFrontmostAppRegular: NSWorkspace.shared.frontmostApplication?.activationPolicy == .regular,
                        deadWindowAppPid: app.pid,
                    ) {
                        FocusTrace.log("  ws \(deadWindowWorkspace.name) is empty: holding native focus (frontmost \(frontmostAppTraceDescription))")
                        // The workspace is empty now. Otherwise macOS activates an app of an invisible workspace
                        // once the dead window's app quits (or leaves that app focused without windows), and
                        // AeroSpace would take that for user intent
                        syncFocusToMacOs(deadWindowFocus)
                    }
                case .macosPopupWindowsContainer, // Don't switch back on popup destruction
                     .workspace, // Workspace is invalid parent for windows
                     .macosMinimizedWindowsContainer: // Don't switch back on minimized windows destruction
                    break
            }
        }
    }

    override func getTitle(_ cm: CancellationMode) async throws -> String { try await macApp.getAxTitle(windowId, cm) ?? "" }
    override func isMacosFullscreen(_ cm: CancellationMode) async throws -> Bool { try await macApp.isMacosNativeFullscreen(windowId, cm) == true }
    override func isMacosMinimized(_ cm: CancellationMode) async throws -> Bool { try await macApp.isMacosNativeMinimized(windowId, cm) == true }

    @MainActor override func nativeFocus() {
        macApp.nativeFocus(windowId)
    }

    override func closeAxWindow() {
        garbageCollect(skipClosedWindowsCache: true)
        macApp.closeAndUnregisterAxWindow(windowId)
    }

    // todo it's part of the window layout and should be moved to layoutRecursive.swift
    /// Parks the window in the corner without waiting for its app. See HiddenWindowPosition
    @MainActor
    func hideInCorner(_ corner: OptimalHideCorner) {
        guard layoutReason == .standard, let nodeMonitor else { return }
        let position: HiddenWindowPosition
        if let hiddenPosition {
            position = hiddenPosition
        } else {
            position = HiddenWindowPosition(previous: lastUnhiddenPosition)
            hiddenPosition = position
        }
        lastRequestedFrame = nil // The next layout of the window must move it out of the corner
        let plan = HideInCornerPlan(
            corner: corner,
            monitorVisibleRect: nodeMonitor.visibleRect,
            monitorRects: monitors.map(\.rect),
            isZoom: macApp.appId == .zoom,
        )
        let windowId = windowId
        macApp.hideInCorner(windowId, position, plan) { size in
            Task.startUnstructured { @MainActor in
                if let window = MacWindow.allWindowsMap[windowId], window.hiddenPosition === position, window.isFloating,
                   !window.isFullscreen, window.floatingRestoreFrame == nil {
                    window.lastFloatingSize = size
                }
            }
        }
    }

    /// See FrozenWindow.unhiddenProportionalPosition
    var unhiddenProportionalPosition: CGPoint? {
        let record = hiddenPosition ?? lastUnhiddenPosition?.takeIf { $0.needsRestoreRetry }
        return record?.proportional ?? record?.resolvedPrevious?.proportional
    }

    @MainActor override func floatingFrame() -> FloatingFrame? {
        if let floatingRestoreFrame { return floatingRestoreFrame }
        let position = hiddenPosition ?? lastUnhiddenPosition
        let resolved = position?.proportional == nil ? position?.resolvedPrevious : position
        let rect = windowServerFrame(windowId)
        if let resolved, let proportional = resolved.proportional, let size = resolved.size ?? lastFloatingSize,
           hiddenPosition != nil || resolved.needsRestoreRetry ||
            resolved.parkedAt.map({ parked in rect.map { isSamePoint($0.topLeftCorner, parked) } == true }) == true {
            return FloatingFrame(proportional: proportional, size: size)
        }
        guard let rect else { return nil }
        return FloatingFrame(rect, on: rect.center.monitorApproximation.rect)
    }

    @MainActor override func restoreFloatingFrame(_ frame: FloatingFrame, on monitor: Rect) {
        let id = windowId
        lastRequestedFrame = nil
        macApp.setAxFrame(id, frame.topLeft(on: monitor), frame.size) {
            Task.startUnstructured { @MainActor in
                guard let window = MacWindow.allWindowsMap[id], window.isFloating, !window.isFullscreen,
                      window.floatingRestoreFrame == frame else { return }
                window.floatingRestoreFrame = nil
            }
        }
    }

    /// Restores the hidden in corner state of the window that the previous AeroSpace instance hid
    @MainActor
    func restoreHiddenInCorner(unhiddenProportionalPosition: CGPoint) {
        hiddenPosition = HiddenWindowPosition(proportional: unhiddenProportionalPosition)
    }

    @MainActor
    func unhideFromCorner() {
        guard layoutReason == .standard else { return }
        guard let hiddenPosition = hiddenPosition ?? lastUnhiddenPosition?.takeIf({ $0.takeRestoreRetry() }) else { return }
        guard let nodeWorkspace else { return } // hiding only makes sense for workspace windows
        guard let parent else { return }

        switch getChildParentRelation(child: self, parent: parent) {
            // Just a small optimization to avoid unnecessary AX calls for non floating windows
            // Tiling windows should be unhidden with layoutRecursive anyway
            case .floatingWindow:
                if isFullscreen || floatingRestoreFrame != nil {
                    // The visible layout supplies both position and size; don't enqueue an intermediate move.
                    macApp.cancelFrameJob(windowId)
                    break
                }
                if let size = hiddenPosition.size { lastFloatingSize = size }
                lastRequestedFrame = nil
                macApp.unhideFloatingFromCorner(
                    windowId,
                    hiddenPosition,
                    workspaceRect: nodeWorkspace.workspaceMonitor.rect,
                    fallbackSize: lastFloatingSize,
                )
            case .macosNativeFullscreenWindow, .macosNativeHiddenAppWindow, .macosNativeMinimizedWindow,
                 .macosPopupWindow, .tiling, .rootTilingContainer, .shimContainerRelation:
                // The hiding job may still be waiting for the app. The window stays where it is (tiling windows are
                // laid out right after)
                macApp.cancelFrameJob(windowId)
        }

        self.hiddenPosition = nil
        lastUnhiddenPosition = hiddenPosition
    }

    override var isHiddenInCorner: Bool {
        hiddenPosition != nil
    }

    override func getAxSize(_ cm: CancellationMode) async throws -> CGSize? {
        try await macApp.getAxSize(windowId, cm)
    }

    override func setAxFrame(_ topLeft: CGPoint?, _ size: CGSize?) {
        // Every refresh lays out every window again. When the frame is the one requested last time, the window is
        // most likely there already: the job checks and leaves the app alone. Otherwise it moves the window right
        // away, so a switch doesn't pay for a check
        let frame = RequestedFrame(topLeft: topLeft, size: size)
        let isRepeated = lastRequestedFrame == frame
        lastRequestedFrame = frame
        macApp.setAxFrame(windowId, topLeft, size, onlyIfChanged: isRepeated)
    }

    override func getAxRect(_ cm: CancellationMode) async throws -> Rect? {
        try await macApp.getAxRect(windowId, cm)
    }
}

private struct RequestedFrame: Equatable {
    let topLeft: CGPoint?
    let size: CGSize?
}

extension Window {
    @MainActor
    func relayoutWindow(on workspace: Workspace, _ cm: CancellationMode, forceTile: Bool = false) async throws {
        let data = forceTile
            ? unbindAndGetBindingDataForNewTilingWindow(workspace, window: self)
            : try await unbindAndGetBindingDataForNewWindow(self.asMacWindow().windowId, self.asMacWindow().macApp, workspace, window: self, cm)
        bind(to: data.parent, adaptiveWeight: data.adaptiveWeight, index: data.index)
    }
}

// The function is private because it's unsafe. It leaves the window in unbound state
@MainActor
private func unbindAndGetBindingDataForNewWindow(
    _ windowId: UInt32,
    _ macApp: MacApp,
    _ workspace: Workspace,
    window: Window?,
    _ cm: CancellationMode,
    prefetchedType: AxUiElementWindowType? = nil,
) async throws -> BindingData {
    let type: AxUiElementWindowType
    if let prefetchedType {
        type = prefetchedType
    } else {
        let windowLevel = getWindowLevel(for: windowId)
        markWindowDetection("level")
        type = try await macApp.getAxUiElementWindowType(windowId, windowLevel, cm)
    }
    return switch type {
        case .popup: BindingData(parent: macosPopupWindowsContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        case .dialog: BindingData(parent: workspace.floatingWindowsContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        case .window: unbindAndGetBindingDataForNewTilingWindow(workspace, window: window)
    }
}

// The function is private because it's unsafe. It leaves the window in unbound state
@MainActor
private func unbindAndGetBindingDataForNewTilingWindow(_ workspace: Workspace, window: Window?) -> BindingData {
    window?.unbindFromParent() // It's important to unbind to get correct data from below
    let mruWindow = workspace.mostRecentWindowRecursive
    if let mruWindow, let tilingParent = mruWindow.parent as? TilingContainer {
        return BindingData(
            parent: tilingParent,
            adaptiveWeight: WEIGHT_AUTO,
            index: mruWindow.ownIndex.orDie() + 1,
        )
    } else {
        return BindingData(
            parent: workspace.rootTilingContainer,
            adaptiveWeight: WEIGHT_AUTO,
            index: INDEX_BIND_LAST,
        )
    }
}

@MainActor
func tryOnWindowDetected(_ window: Window) async {
    switch window.windowParentCases {
        case .tilingContainer, .floatingWindowsContainer, .macosMinimizedWindowsContainer,
             .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer:
            _ = await onWindowDetected(.defaultEnv, CmdIoImpl.emptyStdinIgnoringOut, window)
        case .macosPopupWindowsContainer, .unbound:
            break
    }
}

@MainActor
func onWindowDetected(_ env: CmdEnv, _ io: CmdIo, _ window: Window) async -> Int32ExitCode {
    broadcastEvent(.windowDetected(
        windowId: window.windowId,
        workspace: window.nodeWorkspace?.name,
        appBundleId: window.app.rawAppBundleId,
        appName: window.app.name,
    ))
    markWindowDetection("broadcast")
    var lastExitCode = Int32ExitCode.succ
    for callback in config.onWindowDetected where await callback.matches(window) {
        lastExitCode = await callback.run.run(env.withWindowId(window.windowId), io)
        if !callback.checkFurtherCallbacks {
            return lastExitCode
        }
    }
    return lastExitCode
}

extension WindowDetectedCallback {
    @MainActor
    func matches(_ window: Window) async -> Bool {
        switch self.matcher {
            case .legacy(let matcher):
                if let startupMatcher = matcher.duringAeroSpaceStartup, startupMatcher != isStartup {
                    return false
                }
                if let appId = matcher.appId, appId != window.app.rawAppBundleId {
                    return false
                }
                if let regex = matcher.appNameRegexSubstring, !(window.app.name ?? "").contains(caseInsensitiveRegex: regex) {
                    return false
                }
                if let workspace = matcher.workspace, workspace != window.nodeWorkspace?.name {
                    return false
                }
                // The DevTools title rule mustn't wait for every unrelated app to answer AX.
                if let regex = matcher.windowTitleRegexSubstring, (try? await window.getTitle(.nonCancellable))?.contains(caseInsensitiveRegex: regex) != true {
                    return false
                }
                return true
            case .command(let command):
                return await command.run(.defaultEnv.withWindowId(window.windowId), .emptyStdin).exitCode.rawValue == 0
        }
    }
}

/// A popup of a utility app (Raycast, Spotlight, ...) keeps the focus when a window under it closes. Such apps
/// don't own workspace windows, so macOS won't take the user to another workspace on their behalf
func shouldHoldNativeFocusForEmptyWorkspace(frontmostAppPid: pid_t?, isFrontmostAppRegular: Bool, deadWindowAppPid: pid_t) -> Bool {
    guard let frontmostAppPid else { return true }
    return frontmostAppPid == deadWindowAppPid || isFrontmostAppRegular
}
