@MainActor
func normalizeLayoutReason() async throws {
    for workspace in Workspace.all {
        let windows: [Window] = workspace.allLeafWindowsRecursive
        try await _normalizeLayoutReason(workspace: workspace, windows: windows)
    }
    try await _normalizeLayoutReason(workspace: focus.workspace, windows: macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self))
    try await validateStillPopups()
}

/// `prefetched` saves AX requests for windows whose state is already known
@MainActor
func normalizeLayoutReason(newlyDetectedWindows windows: [Window], prefetched: [UInt32: NewWindowDescription]) async throws {
    for window in windows {
        // Popups don't belong to workspaces. validateStillPopups is left to the complete refresh
        guard let workspace = window.nodeWorkspace else { continue }
        try await _normalizeLayoutReason(workspace: workspace, windows: [window], prefetched[window.windowId])
    }
}

@MainActor
private func validateStillPopups() async throws {
    for node in macosPopupWindowsContainer.children {
        let popup = (node as! MacWindow)
        let windowLevel = getWindowLevel(for: popup.windowId)
        if try await popup.isWindowHeuristic(windowLevel, .cancellable) {
            try await popup.relayoutWindow(on: focus.workspace, .cancellable)
            await tryOnWindowDetected(popup)
        }
    }
}

@MainActor
private func _normalizeLayoutReason(workspace: Workspace, windows: [Window], _ prefetched: NewWindowDescription? = nil) async throws {
    for window in windows {
        let isMacosFullscreen = if let prefetched { prefetched.isMacosFullscreen } else { try await window.isMacosFullscreen(.cancellable) }
        let isMacosMinimized = if let prefetched {
            prefetched.isMacosMinimized
        } else {
            try await (!isMacosFullscreen).andAsync { @MainActor @Sendable in try await window.isMacosMinimized(.cancellable) }
        }
        // A timeout is not evidence that a native Space went away. Keep its binding until the app answers.
        if shouldSkipAxRequests(for: window.app.pid) {
            if window.layoutReason != .standard { retryLayoutAfterAxCooldown(pid: window.app.pid) }
            continue
        }
        try checkCancellation()
        if isMacosFullscreen {
            window.enterNativeLayout(workspace.macOsNativeFullscreenWindowsContainer)
        } else if isMacosMinimized {
            window.enterNativeLayout(macosMinimizedWindowsContainer)
        } else if !config.automaticallyUnhideMacosHiddenApps && (window as? MacWindow)?.macApp.nsApp.isHidden == true {
            window.enterNativeLayout(workspace.macOsNativeHiddenAppsWindowsContainer)
        } else if case .macos(let prevParentKind) = window.layoutReason {
            try await exitMacOsNativeUnconventionalState(window: window, prevParentKind: prevParentKind, workspace: workspace, .cancellable)
        }
    }
}

extension Window {
    /// Shared by explicit commands and AX notifications. Transitions between native states must never
    /// replace the original floating/tiling parent with a temporary container.
    @MainActor func enterNativeLayout(_ container: NonLeafTreeNodeObject) {
        guard let parent, parent !== container else { return }
        if case .standard = layoutReason {
            layoutReason = .macos(prevParentKind: parent.kind)
            nativeReturnParent = parent as? TilingContainer
            nativeReturnIndex = ownIndex
        }
        (self as? MacWindow)?.macApp.cancelFrameJob(windowId)
        bind(to: container, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
    }
}

@MainActor
func exitMacOsNativeUnconventionalState(
    window: Window,
    prevParentKind: NonLeafTreeNodeKind,
    workspace: Workspace,
    _ cm: CancellationMode,
) async throws {
    window.layoutReason = .standard
    switch prevParentKind {
        case .floatingWindowsContainer:
            window.bindAsFloatingWindow(to: workspace)
        case .workspace:
            break // Not possible
        case .tilingContainer:
            if let parent = window.nativeReturnParent, parent.nodeWorkspace == workspace, let index = window.nativeReturnIndex {
                window.bind(to: parent, adaptiveWeight: WEIGHT_AUTO, index: min(index, parent.children.count))
            } else {
                try await window.relayoutWindow(on: workspace, cm, forceTile: true)
            }
        case .macosPopupWindowsContainer: // Since the window was minimized/fullscreened it was mistakenly detected as popup. Relayout the window
            try await window.relayoutWindow(on: workspace, cm)
        case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer: // wtf case, should never be possible. But If encounter it, let's just re-layout window
            try await window.relayoutWindow(on: workspace, cm)
    }
    window.nativeReturnParent = nil
    window.nativeReturnIndex = nil
}
