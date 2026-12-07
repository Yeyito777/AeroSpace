import AppKit
import Common

@MainActor
var appForTests: (any AbstractApp)? = nil

@MainActor
private var focusedApp: (any AbstractApp)? {
    get async throws {
        if isUnitTest {
            return appForTests
        } else {
            check(appForTests == nil)
            return switch NSWorkspace.shared.frontmostApplication {
                case let frontmostApplication?: try await MacApp.getOrRegister(frontmostApplication)
                case nil: nil
            }
        }
    }
}

@MainActor
func getNativeFocusedWindow(_ cm: CancellationMode) async throws -> Window? {
    try await focusedApp?.getFocusedWindow(cm)
}

enum NativeFocusQuery {
    case answered(Window?)
    /// The frontmost app didn't answer in time. Nothing is known about the native focus
    case timedOut
}

/// getNativeFocusedWindow for a hotkey: it must not wait for a busy frontmost app (a game rendering, an app that is
/// launching). The complete refresh after the session gets the native focus anyway. The query goes on in the background
@MainActor
func getNativeFocusedWindow(within deadline: Duration) async -> NativeFocusQuery {
    if isUnitTest { return .answered(try? await getNativeFocusedWindow(.cancellable)) }
    let race = NativeFocusQueryRace()
    let windowId: UInt32?? = await withCheckedContinuation { cont in
        race.continuation = cont
        Task.startUnstructured { @MainActor in
            let window = try? await getNativeFocusedWindow(.cancellable)
            race.finish(.some(window?.windowId))
        }
        Task.startUnstructured { @MainActor in
            try? await Task.sleep(for: deadline)
            race.finish(.none)
        }
    }
    return switch windowId {
        case .some(let windowId): .answered(windowId.flatMap { Window.get(byId: $0) })
        case .none: .timedOut
    }
}

@MainActor
private final class NativeFocusQueryRace {
    var continuation: CheckedContinuation<UInt32??, Never>?
    func finish(_ result: UInt32??) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}
