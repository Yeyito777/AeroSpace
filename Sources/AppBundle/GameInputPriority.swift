import AppKit
import PrivateApi

/// On macOS 15, AnyCraft in Game Mode can throttle the two processes
/// needed to switch away from the game. Leave all other apps alone.
@MainActor
enum GameInputPriority {
    private static var monitor: Task<Void, Never>?

    private static var playing: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "io.yeyito.anycraft"
    }

    static func update() {
        monitor?.cancel()
        monitor = nil
        guard playing else { return }
        // Game Mode may engage after activation, or later from the Game menu.
        // Only inspect our own task role until a real demotion occurs.
        monitor = Task { @MainActor in
            var interval = Duration.milliseconds(100)
            while !Task.isCancelled && playing {
                if restoreWindowManagerRole() {
                    await restoreInputServices()
                    // macOS can demote the services just after the UI app.
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled && playing else { return }
                    await restoreInputServices()
                }
                try? await Task.sleep(for: interval)
                interval = min(interval * 2, .seconds(1))
            }
        }
    }
}

// Listing processes and reading executable paths can take several milliseconds.
// Keep that work off the thread handling workspace shortcuts.
@concurrent
private func restoreInputServices() async {
    guard !Task.isCancelled else { return }
    restoreKarabinerInput()
}
