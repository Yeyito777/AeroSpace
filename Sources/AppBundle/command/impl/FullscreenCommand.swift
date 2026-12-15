import AppKit
import Common

struct FullscreenCommand: Command {
    let args: FullscreenCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode {
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        guard let window = target.windowOrNil else {
            return .fail(io.err(noWindowIsFocused))
        }
        let newState: Bool = switch args.toggle {
            case .on: true
            case .off: false
            case .toggle: !window.isFullscreen
        }
        if newState == window.isFullscreen {
            switch args.failIfNoop {
                case true: return .fail
                case false:
                    let msg = newState
                        ? "Already fullscreen. Tip: use --fail-if-noop to exit with non-zero code"
                        : "Already not fullscreen. Tip: use --fail-if-noop to exit with non-zero code"
                    return .succ(io.err(msg))
            }
        }
        return window.setInPlaceFullscreen(newState, noOuterGaps: args.noOuterGaps, io: io)
    }
}

extension Window {
    @MainActor
    func setInPlaceFullscreen(_ newState: Bool, noOuterGaps: Bool, io: CmdIo) -> BinaryExitCode {
        guard layoutReason == .standard else {
            return .fail(io.err("Exit native fullscreen or restore the window first"))
        }
        if newState && isFloating {
            guard let frame = floatingFrame() else {
                return .fail(io.err("Can't read the floating window's restore frame"))
            }
            floatingRestoreFrame = frame
            lastFloatingSize = frame.size
        }
        isFullscreen = newState
        noOuterGapsInFullscreen = noOuterGaps

        // Focus on its own workspace
        markAsMostRecentChild()
        return .succ
    }
}

let noWindowIsFocused = "No window is focused"
