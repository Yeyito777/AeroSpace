import AppKit
import Common

@MainActor
private var activeRefreshTask: Task<(), any Error>? = nil

@MainActor
final class NativeFocusSyncRequest: Sendable {
    var isRequested = false
}

@TaskLocal
var nativeFocusSyncRequest: NativeFocusSyncRequest? = nil

@MainActor
func requestNativeFocusSync() {
    nativeFocusSyncRequest?.isRequested = true
}

@MainActor
func syncFocusToMacOs(_ target: LiveFocus) {
    FocusTrace.log("sync native focus to \(target.traceDescription) (frontmost \(frontmostAppTraceDescription))")
    if let window = target.windowOrNil {
        window.nativeFocus()
    } else {
        // AeroSpace workspaces are virtual. Owning native focus while an empty
        // workspace is active prevents macOS from surfacing an app whose
        // windows belong to a hidden workspace.
        activateAeroSpaceAsFocusSink()
    }
}

@MainActor
func scheduleCancellableCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    optimisticallyPreLayoutWorkspaces: Bool = false,
) {
    let request = WindowDetectionScheduler.CompleteRefreshRequest(
        event: event,
        optimisticallyPreLayoutWorkspaces: optimisticallyPreLayoutWorkspaces,
    )
    if windowDetectionScheduler.deferCompleteRefreshIfDetecting(request) { return }
    activeRefreshTask?.cancel()
    let delay = completeRefreshCoalescingDelay(event)
    activeRefreshTask = Task.startUnstructured { @MainActor in
        if let delay { try await Task.sleep(for: delay) }
        try checkCancellation()
        await runHeavyCompleteRefreshSession(
            event,
            assumeCancellable: true,
            optimisticallyPreLayoutWorkspaces: optimisticallyPreLayoutWorkspaces,
        )
    }
}

/// A complete refresh asks every app for its windows and lays out every window again. Clicks (a game gets plenty) and
/// window moves (every window that a layout moves reports one) come in bursts: one refresh after the burst does. A
/// scheduled refresh replaces the previous one, so the delay starts again with every event of the burst
func completeRefreshCoalescingDelay(_ event: RefreshSessionEvent) -> Duration? {
    switch event {
        case .globalObserverLeftMouseUp: .milliseconds(50)
        case .ax(let notif) where notif == kAXMovedNotification || notif == kAXResizedNotification: .milliseconds(50)
        default: nil
    }
}

@MainActor
func cancelActiveCompleteRefresh() {
    activeRefreshTask?.cancel()
    activeRefreshTask = nil
}

@MainActor
func runHeavyCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    assumeCancellable: Bool,
    layoutWorkspaces shouldLayoutWorkspaces: Bool = true,
    optimisticallyPreLayoutWorkspaces: Bool = false,
) async {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { signposter.endInterval(#function, state) }
    if !TrayMenuModel.shared.isEnabled { return }
    FocusTrace.log("complete refresh: \(event), frontmost \(frontmostAppTraceDescription)")
    let start = ContinuousClock.now
    defer {
        let duration = ContinuousClock.now - start
        if duration > .milliseconds(30) { FocusTrace.log("  complete refresh (\(event)) took \(duration.ms)ms") }
    }
    let res = await Result {
        try await $refreshSessionEvent.withValue(event) {
            let nativeFocused = try await getNativeFocusedWindow(.cancellable)
            if let nativeFocused { try await debugWindowsIfRecording(nativeFocused, .cancellable) }
            updateFocusCache(nativeFocused)

            if shouldLayoutWorkspaces && optimisticallyPreLayoutWorkspaces { try await layoutWorkspaces() }

            await refreshModel_nonCancellable()
            try await refresh()
            if event.isStartup { try await restoreStartupWorld() }
            gcMonitors()

            updateTrayText()
            SecureInputPanel.shared.refresh()
            try await normalizeLayoutReason()
            if shouldLayoutWorkspaces { try await layoutWorkspaces() }
        }
    }
    switch res {
        case .success(()): schedulePersistentWorldSave()
        case .failure(let err as CancellationError): check(assumeCancellable, "Non cancellable refresh session was canceled: \(err) (\(type(of: err)))")
        case .failure(let err): die("Illegal error: \(err)")
    }
}

@MainActor
func runLightSession<T>(
    _ event: RefreshSessionEvent,
    _: RunSessionGuard,
    body: @MainActor () async throws -> T,
) async throws -> T {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { signposter.endInterval(#function, state) }
    activeRefreshTask?.cancel() // Give priority to runSession
    activeRefreshTask = nil
    FocusTrace.log("light session: \(event), frontmost \(frontmostAppTraceDescription)")
    let start = ContinuousClock.now
    let syncRequest = NativeFocusSyncRequest()
    return try await $nativeFocusSyncRequest.withValue(syncRequest) {
        try await $refreshSessionEvent.withValue(event) {
            switch await getNativeFocusedWindow(within: lightSessionNativeFocusDeadline) {
                case .answered(let nativeFocused):
                    if let nativeFocused { try await debugWindowsIfRecording(nativeFocused, .cancellable) }
                    updateFocusCache(nativeFocused)
                case .timedOut:
                    FocusTrace.log("  frontmost app didn't tell its focused window in \(lightSessionNativeFocusDeadline.ms)ms: going on without it")
            }
            let queried = ContinuousClock.now
            let focusBefore = focus

            await refreshModel_nonCancellable()
            let result = try await body()
            await refreshModel_nonCancellable()

            let focusAfter = focus

            updateTrayText()
            SecureInputPanel.shared.refresh()
            if !event.isFocusFollowsMouse { try await layoutWorkspaces(recheckParkedWindows: false) }
            let laidOut = ContinuousClock.now
            if focusBefore != focusAfter || syncRequest.isRequested {
                syncFocusToMacOs(focusAfter)
            }
            FocusTrace.log("  light session took \((ContinuousClock.now - start).ms)ms (native focus query \((queried - start).ms)ms, command and layout \((laidOut - queried).ms)ms)")
            if !event.isFocusFollowsMouse { scheduleCancellableCompleteRefreshSession(event) }
            schedulePersistentWorldSave()
            return result
        }
    }
}

/// See getNativeFocusedWindow(within:). Most apps answer in 1-3 ms
private let lightSessionNativeFocusDeadline: Duration = .milliseconds(10)

struct RunSessionGuard: Sendable {
    @MainActor
    static var isServerEnabled: RunSessionGuard? { TrayMenuModel.shared.isEnabled ? forceRun : nil }
    @MainActor
    static func isServerEnabled(orIsEnableCommand command: (any Command)?) -> RunSessionGuard? {
        command is EnableCommand ? .forceRun : .isServerEnabled
    }
    @MainActor
    static func checkServerIsEnabledOrDie(
        file: StaticString = #fileID,
        line: Int = #line,
        column: Int = #column,
        function: String = #function,
    ) -> RunSessionGuard {
        .isServerEnabled ?? dieT("server is disabled", file: file, line: line, column: column, function: function)
    }
    static let forceRun = RunSessionGuard()
    private init() {}
}

@MainActor
func refreshModel_nonCancellable() async {
    if refreshSessionEvent?.isFocusFollowsMouse == true {
        await checkOnFocusChangedCallbacks_nonCancellable()
    } else {
        Workspace.garbageCollectUnusedWorkspaces()
        await checkOnFocusChangedCallbacks_nonCancellable()
        normalizeContainers()
    }
}

@MainActor
private func refresh() async throws {
    // Garbage collect terminated apps and windows before working with all windows
    let registrationsBeforeSnapshot = MacWindow.registrationCount
    let mapping = try await MacApp.refreshAllAndGetAliveWindowIds(frontmostAppBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    let aliveWindowIds = mapping.values.flatMap(id).toSet()

    for window in MacWindow.allWindows {
        if isDeadAfterWindowsSnapshot(
            windowId: window.windowId,
            registrationIndex: window.registrationIndex,
            aliveWindowIds: aliveWindowIds,
            registrationsBeforeSnapshot: registrationsBeforeSnapshot,
        ) {
            window.garbageCollect(skipClosedWindowsCache: false)
        }
    }
    for (app, windowIds) in mapping {
        for windowId in windowIds {
            try await MacWindow.getOrRegister(windowId: windowId, macApp: app)
        }
    }

    // Garbage collect workspaces after apps, because workspaces contain apps.
    Workspace.garbageCollectUnusedWorkspaces()
}

/// A window registered while the snapshot was being taken (e.g. by a window detection session or by
/// getNativeFocusedWindow of a concurrent session) may be missing from the snapshot, but it's not dead
func isDeadAfterWindowsSnapshot(
    windowId: UInt32,
    registrationIndex: UInt64,
    aliveWindowIds: Set<UInt32>,
    registrationsBeforeSnapshot: UInt64,
) -> Bool {
    !aliveWindowIds.contains(windowId) && registrationIndex < registrationsBeforeSnapshot
}

func refreshObs(_: AXObserver, _: AXUIElement, notif: CFString, _: UnsafeMutableRawPointer?) {
    let notif = notif as String
    Task.startUnstructured { @MainActor in
        if !TrayMenuModel.shared.isEnabled { return }
        scheduleCancellableCompleteRefreshSession(.ax(notif))
    }
}

/// Bounds the layout retries for an app that stays unresponsive. Retries resume once they have been quiet for a while
struct AxCooldownLayoutRetryBudget {
    static let maxConsecutiveRetries = 5
    static let resetAfter: Duration = .seconds(5)

    private var retries = 0
    private var lastRetry: ContinuousClock.Instant? = nil

    mutating func takeRetry(now: ContinuousClock.Instant) -> Bool {
        if let lastRetry, now - lastRetry > Self.resetAfter { retries = 0 }
        if retries >= Self.maxConsecutiveRetries { return false }
        retries += 1
        lastRetry = now
        return true
    }
}

@MainActor private var axCooldownLayoutRetryBudget = AxCooldownLayoutRetryBudget()
@MainActor private var axCooldownLayoutRetryTask: Task<(), Never>? = nil

/// AX requests to an app in its circuit breaker cooldown are dropped (see AxAppCircuitBreakerState). A dropped frame
/// change leaves the window where it was, e.g. on screen on top of another workspace, and nothing else might lay the
/// windows out again soon. From any thread
func retryLayoutAfterAxCooldown(pid: pid_t) {
    Task.startUnstructured { @MainActor in
        if axCooldownLayoutRetryTask != nil { return } // The scheduled refresh lays out every window
        guard axCooldownLayoutRetryBudget.takeRetry(now: .now) else { return }
        let delay = (axCooldownRemaining(for: pid) ?? .zero) + .milliseconds(10)
        axCooldownLayoutRetryTask = Task.startUnstructured { @MainActor in
            try? await Task.sleep(for: delay)
            axCooldownLayoutRetryTask = nil
            scheduleCancellableCompleteRefreshSession(.axCooldownLayoutRetry)
        }
    }
}

enum OptimalHideCorner {
    case bottomLeftCorner, bottomRightCorner
}

/// Frame writes are asynchronous on separate app threads. Enqueuing the reveal first doesn't
/// prevent a fast terminal from disappearing before a slower browser reaches the display.
/// Only parking waits, never layout, focus, or the next hotkey.
struct WorkspaceReveal: Sendable {
    let centers: [UInt32: CGPoint]

    @MainActor
    init(_ workspace: Workspace, monitor: Monitor) {
        let tiles = workspace.rootTilingContainer.allLeafWindowsRecursive
        let fullscreen = workspace.mostRecentWindowRecursive
        if let fullscreen, fullscreen.isFullscreen, fullscreen.layoutReason == .standard {
            centers = [fullscreen.windowId: monitor.visibleRect.center]
        } else {
            centers = Dictionary(uniqueKeysWithValues: tiles.compactMap { window in
                window.lastAppliedLayoutPhysicalRect.map { (window.windowId, $0.center) }
            })
        }
    }

    func isReady(frame: (UInt32) -> Rect?) -> Bool {
        // Apps can round the requested size to cell boundaries or enforce a minimum width.
        centers.allSatisfy { id, center in frame(id)?.contains(center) == true }
    }

    @concurrent
    func waitForArrival() async throws -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(50)
        while !isReady(frame: { windowServerFrame($0, onlyOnScreen: true) }) {
            if ContinuousClock.now >= deadline { return false }
            try await Task.sleep(for: .milliseconds(2))
        }
        return true
    }
}

@MainActor
final class WorkspaceHandoff {
    static var pending: [CGPoint: WorkspaceHandoff] = [:]
    let destination: String
    var outgoing: Set<UInt32> = []
    var task: Task<(), any Error>?

    private init(destination: String) { self.destination = destination }

    static func update(_ monitor: Monitor, workspace: Workspace, restoring: Bool, corner: OptimalHideCorner) {
        let point = monitor.rect.topLeftCorner
        // A complete refresh can arrive before the switch finishes. Keep the same deadline.
        if pending[point]?.destination == workspace.name { return }
        pending.removeValue(forKey: point)?.task?.cancel()
        guard restoring else { return }
        let reveal = WorkspaceReveal(workspace, monitor: monitor)
        guard !reveal.centers.isEmpty else { return }
        let handoff = WorkspaceHandoff(destination: workspace.name)
        pending[point] = handoff
        let start = ContinuousClock.now
        handoff.task = Task.startUnstructured { @MainActor in
            let arrived = try await reveal.waitForArrival()
            guard pending[point] === handoff else { return }
            pending[point] = nil
            guard TrayMenuModel.shared.isEnabled else { return }
            let status = arrived ? "ready" : "timeout"
            FocusTrace.log("  ws \(handoff.destination) reveal \(status) in \((ContinuousClock.now - start).ms)ms; releasing \(handoff.outgoing.count) outgoing windows")
            for id in handoff.outgoing {
                guard let window = MacWindow.allWindowsMap[id], !window.isHiddenInCorner,
                      let source = window.nodeWorkspace, !source.isVisible,
                      source.workspaceMonitor.rect.topLeftCorner == point,
                      source.workspaceMonitor.activeWorkspace.name == handoff.destination else { continue }
                window.hideInCorner(corner)
            }
        }
    }
}

@MainActor
func layoutWorkspaces(recheckParkedWindows: Bool = true) async throws {
    if !TrayMenuModel.shared.isEnabled {
        WorkspaceHandoff.pending.removeAll()
        for workspace in Workspace.all {
            workspace.allLeafWindowsRecursive.forEach { ($0 as! MacWindow).unhideFromCorner() } // todo as!
            try await workspace.layoutWorkspace() // Unhide tiling windows from corner
        }
        return
    }
    let monitors = monitors
    var monitorToOptimalHideCorner: [CGPoint: OptimalHideCorner] = [:]
    for monitor in monitors {
        let xOff = monitor.width * 0.1
        let yOff = monitor.height * 0.1
        // brc = bottomRightCorner
        let brc1 = monitor.rect.bottomRightCorner + CGPoint(x: 2, y: -yOff)
        let brc2 = monitor.rect.bottomRightCorner + CGPoint(x: -xOff, y: 2)
        let brc3 = monitor.rect.bottomRightCorner + CGPoint(x: 2, y: 2)

        // blc = bottomLeftCorner
        let blc1 = monitor.rect.bottomLeftCorner + CGPoint(x: -2, y: -yOff)
        let blc2 = monitor.rect.bottomLeftCorner + CGPoint(x: xOff, y: 2)
        let blc3 = monitor.rect.bottomLeftCorner + CGPoint(x: -2, y: 2)

        func contains(_ monitor: Monitor, _ point: CGPoint) -> Int { monitor.rect.contains(point) ? 1 : 0 }
        let important = 10

        let corner: OptimalHideCorner =
            monitors.sumOfInt { contains($0, blc1) + contains($0, blc2) + important * contains($0, blc3) } <
            monitors.sumOfInt { contains($0, brc1) + contains($0, brc2) + important * contains($0, brc3) }
            ? .bottomLeftCorner
            : .bottomRightCorner
        monitorToOptimalHideCorner[monitor.rect.topLeftCorner] = corner
    }

    // Keep the outgoing tiles under the incoming workspace until WindowServer sees its frames.
    for monitor in monitors {
        let workspace = monitor.activeWorkspace
        let windows = workspace.allLeafWindowsRecursive
        let restoring = windows.contains { $0.isHiddenInCorner && (!$0.isFloating || $0.isFullscreen) && $0.layoutReason == .standard }
        windows.forEach { ($0 as! MacWindow).unhideFromCorner() } // todo as!
        try await workspace.layoutWorkspace()
        WorkspaceHandoff.update(monitor, workspace: workspace, restoring: restoring,
                                corner: monitorToOptimalHideCorner[monitor.rect.topLeftCorner] ?? .bottomRightCorner)
    }
    for workspace in Workspace.all where !workspace.isVisible {
        let point = workspace.workspaceMonitor.rect.topLeftCorner
        let corner = monitorToOptimalHideCorner[point] ?? .bottomRightCorner
        for window in workspace.allLeafWindowsRecursive {
            // A light session is followed by a complete refresh. Don't cancel an in-flight hide or
            // queue AX reads for every other background app on the hotkey path.
            if !recheckParkedWindows && window.isHiddenInCorner { continue }
            if !window.isHiddenInCorner, let handoff = WorkspaceHandoff.pending[point] {
                handoff.outgoing.insert(window.windowId)
                continue
            }
            (window as! MacWindow).hideInCorner(corner) // todo as!
        }
    }
}

@MainActor
private func normalizeContainers() {
    // Can't do it only for visible workspace because most of the commands support --window-id and --workspace flags
    for workspace in Workspace.all {
        workspace.normalizeContainers()
    }
}
