# Personal AeroSpace setup

Snapshot of the configuration used with the
`main` branch of this fork. The application's fork
code is in the normal repository source directories; these are the personal
settings and companion helpers, not a replacement for the upstream defaults.

## Contents

- `aerospace.toml`: exact current `~/.aerospace.toml`.
- `aerospace/`: source files from `~/.config/aerospace`, including older
  helpers retained locally. The current TOML determines which shortcuts run.
- `scripts/`: the zsh venv-context hook from the separate
  [st fork](https://github.com/Yeyito777/yeyito-term). The terminal launcher
  itself (`st-aerospace-launch`) is a compiled program built, tested and
  installed with st (`macos/aerospace_launch.c`, `make install-app`).
- `tests/`: the shell-context regression test from that st checkout.
- `launchagents/`: Command/Option swap and Raycast workspace-helper setup.
- `manifest.json`: original source paths and SHA-256 hashes of snapshot files.

No credentials, full shell configuration, Karabiner configuration, cache/state
files, backup files, logs, or compiled binaries are included.

## Main shortcuts

Names below are AeroSpace's logical modifiers. With the included Command ↔
Option mapping, `alt` means the **physical Command key**.

| Shortcut | Action |
| --- | --- |
| Alt+Shift+Enter | New st terminal in `$HOME` |
| Alt+Shift+Space | New st in the focused st child's local working directory, reactivating its Python venv when available; otherwise normal launch |
| Alt+Shift+L | Exocortex in a new st window |
| Alt+Shift+; | Exocortex over the `whale` SSH alias |
| Alt+Shift+M | `~/Notes/main.md` in nvim in a new st window |
| Alt+Shift+N | Whale Cal over the `whale` SSH alias in a new st window |
| Alt+O / Alt+D / Alt+Shift+D | Insert/delete numeric workspaces |
| Alt+Enter | Move the focused window to the far-left edge |
| Alt+Period | Fill the current workspace without switching macOS Spaces; press again to restore |
| Alt+M or Alt+Shift+Period | Toggle just the focused window between floating and tiling |
| Alt+Comma | Focus the next monitor. With one display, switch between native fullscreen and the last regular window on this tag; if none is in native fullscreen, act like Alt+Period. |
| Alt+Shift+Comma | Move the focused window to the other monitor (focus follows) |
| Ctrl+Minus | Type an em dash |

Regular windows from all apps tile by default. Dialogs and vimbrowser
DevTools float. Alt+M replaces the old shortcut for workspace M. In native
fullscreen it changes the window's layout on exit without leaving the Space.
Alt+J/K navigate right/left through tiles and floating windows, with native
fullscreen windows at the right end of the row. The native green button
still uses macOS Spaces and their transition animation.

## Game Mode and keyboard input

On macOS 15, bringing AnyCraft to the front with Game Mode enabled can
delay workspace shortcuts during a build. This fork checks its own
scheduling role while `io.yeyito.anycraft` is frontmost. If macOS assigns
the throttled role, AeroSpace requests the normal background UI role and
clears the background flag on the current user's throttled Karabiner core
and console services. The system service, device driver, game and build
processes keep their existing priorities. No separate launch agent is needed.

To check after a macOS or Karabiner update, compare `ps -axo pid,pri,comm`
with the game in front and with a terminal in front. On macOS 15.6.1 the
AeroSpace main thread returned from 4 to 46 and the two Karabiner services
from 4 to 20. Changing Karabiner's installation paths may require updating
the two exact paths in `Sources/PrivateApi/game_input.c`.

## Restore

These are machine-specific files. Review them first and back up your existing
configuration. Replace `/Users/yeyito` in the TOML, scripts and launch agents
if your home directory differs. AeroSpace executable paths in bindings must
be absolute; `~` is not expanded there.

1. Install this AeroSpace fork and the native macOS st fork (`make
   install-app` installs st.app with its `st-aerospace-launch`). The launcher
   claims a warm `st --spare`, talks to AeroSpace's socket directly and uses
   the managed-window reveal handshake (`SIGUSR1`), so it is not compatible
   with an arbitrary stock st build. `launch-exocortex.sh` delegates to it.
   Later AeroSpace upgrades: `aerospace restart --install <new AeroSpace.app>`
   keeps every window where it is.
2. Copy `aerospace.toml` to `~/.aerospace.toml` and the contents of
   `aerospace/` to `~/.config/aerospace/`. Preserve executable permissions.
3. `scripts/st-shell-context.zsh` is installed with st.app; the copy here is
   for reference.
4. Add the following at the **end** of `~/.zshrc`:

   ```zsh
   [[ -r "$HOME/Applications/st.app/Contents/Resources/bin/st-shell-context.zsh" ]] &&
     source "$HOME/Applications/st.app/Contents/Resources/bin/st-shell-context.zsh"
   ```

   Source that file once in existing shells, or open new terminals. The hook
   publishes only `VIRTUAL_ENV` in private per-shell files, not secrets or the
   full environment. The new shell sources the venv's `bin/activate`, retaining
   a working `deactivate`. It does not clone arbitrary shell functions, Conda
   environments, or a remote SSH environment.
5. Optionally restore the launch agents to `~/Library/LaunchAgents/` and load
   them with `launchctl bootstrap gui/$(id -u) PATH_TO_PLIST`. The key-swap
   agent changes both left and right Command/Option keys system-wide.
   Before loading the Raycast agent, compile its helper:

   ```sh
   swiftc ~/.config/aerospace/raycast-current-workspace.swift \
     -o ~/.config/aerospace/raycast-current-workspace
   ```

6. Run `aerospace reload-config`.

Exocortex shortcuts additionally depend on `~/.local/bin/exocortex`,
`~/Desktop/Exocortex`, Bun, and (for the remote shortcut) a configured `whale`
SSH alias. The em-dash helper requires macOS automation/accessibility
permissions. The Raycast helper requires Raycast and AeroSpace.

## Refresh and verify

From this repository root:

```sh
python3 personal-config/sync-from-home.py         # list the explicit allowlist
python3 personal-config/sync-from-home.py --write # refresh snapshots and hashes
zsh -f personal-config/tests/test_shell_context.zsh
```

Tests require macOS; the venv test also requires Python 3. Review the Git diff
before committing: this is a public repository.
