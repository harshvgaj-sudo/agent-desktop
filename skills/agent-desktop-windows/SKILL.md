---
name: agent-desktop-windows
tags: windows-automation, accessibility, uia, ai-agent, gui-automation, cli
requirements:
  - agent-desktop
description: >
  Windows platform guide for the agent-desktop CLI. Lists per command group
  what works on Windows and what refuses, the first-contact gotchas
  (PowerShell ref quoting, minimized windows, headed-only input), and where
  to find shell surfaces, notifications, the cursor overlay, UIPI elevation,
  Chromium/Electron settle behavior and troubleshooting.
  Triggers on: "windows desktop automation", "UIA tree", "automate Windows app",
  "agent-desktop on Windows", "elevated window input blocked", "E_ACCESSDENIED",
  or any Windows GUI interaction task.
---

# agent-desktop-windows

The observe-act loop, ref system, JSON envelope, sessions and tracing are the
same on every platform. This file covers only what differs on Windows.

Requires Windows 10 1809+ / Windows Server 2019+ (x64 or ARM64). Run it in the
interactive desktop session of the signed-in user. Session 0 (services and
SYSTEM tasks), Server Core, the secure desktop (UAC prompts, the sign-in
screen), a locked desktop and another user's session are not supported:
observation, actions and capture there fail or return nothing.

## Capability Table

| Group | Commands | Status on Windows |
|-------|----------|-------------------|
| Observation | `snapshot`, `find`, `get`, `is`, `screenshot` | Works. Surfaces are `window`, `focused`, a Chromium modal as `sheet`, and an open application menu as `menu` |
| Surfaces | `list-surfaces` | Works. Lists `window`, `focused` and `sheet` per process, plus `menu` with `item_count` while a menu is open |
| Shell surfaces | `open-system-surface` | Works for `start-menu`, `taskbar`, `system-tray`, `system-tray-overflow` and `action-center`, and returns the window `snapshot --surface <kind>` reads. `quick-settings` returns `INVALID_ARGS` naming `action-center` |
| Ref interaction | `click`, `right-click`, `type`, `set-value`, `clear`, `select`, `toggle`, `check`, `uncheck`, `expand`, `collapse`, `scroll`, `scroll-to` | Works, semantic in headless and `--headed` mode. `right-click` and `type` need `--headed` and return `POLICY_DENIED` headless |
| Multi-click and focus | `double-click`, `triple-click`, `focus` | Works with global `--headed` only |
| Keyboard and mouse | `press`, `hover`, `drag`, `mouse-click`, `mouse-move`, `mouse-wheel` | Works. Cursor-moving input needs `--headed`. First Contact covers `press --app` |
| Held input | `key-down`, `key-up`, `mouse-down`, `mouse-up` | Fails closed on every platform with `ACTION_NOT_SUPPORTED`. A headless `mouse-down` or `mouse-up` returns `POLICY_DENIED` first |
| App and window | `launch`, `close-app`, `list-windows`, `list-apps`, `focus-window`, `resize-window`, `move-window`, `minimize`, `maximize`, `restore` | Works. First Contact covers the name `launch` takes |
| Displays | `list-displays` | Works |
| Clipboard | `clipboard-get`, `clipboard-set`, `clipboard-clear` | Works; typed text and image content |
| Wait | `wait` | Works for ms, `--element`, `--window`, `--text`, `--menu`, `--menu-closed`, `--event` and `--notification` |
| Notifications | `list-notifications`, `dismiss-notification`, `dismiss-all-notifications`, `notification-action` | Works over the Action Center. Pass `--headed` when the center is closed |
| Cursor overlay | `cursor-overlay` | Works. `enable` returns `data.rendered: true` only after the renderer acknowledges over its pipe. See `references/shell-and-overlay.md` |
| System | `status`, `permissions`, `version`, `batch`, `skills`, `session`, `trace` | Works |

## Interactive Desktop Station Routing (`WinSta0\default`)

When AI agents or background processes execute in subshells or sandboxes, Windows isolates them into non-interactive window stations (e.g. `WinSta0\exebox-...`). Direct calls to `agent-desktop` fail with:
```json
{
  "ok": false,
  "error": {
    "code": "INTERNAL",
    "message": "EnumWindows failed to enumerate top-level windows",
    "platform_detail": "Win32 error: 0; station: WinSta0; desktop: exebox-...",
    "details": {
      "win32_error": 0,
      "window_station": "WinSta0",
      "desktop": "exebox-..."
    },
    "suggestion": "Run agent-desktop in the interactive user desktop session (WinSta0\\default). Background sandboxes or services run in an isolated window station."
  }
}
```

**The Solution:** Execute desktop commands through `agent-desk` or `agent-desktop` (both shims route through the `WinSta0\default` station bridge in PowerShell and CMD):
```powershell
agent-desk <command> [args...]
```
or from CMD:
```cmd
agent-desk <command> [args...]
```

### Bridge Capabilities & Invariants
- **Global PATH Availability:** `agent-desk` and `agent-desktop` are globally available on User PATH (`.ps1` and `.cmd` shims in `%APPDATA%\npm`). No absolute file paths are required.
- **Interactive Session Targeting:** The bridge executes the target binary with `STARTUPINFO.lpDesktop = @"WinSta0\default"`, seamlessly routing actions to the active, visible Windows desktop session.
- **Ref Quoting Normalization:** In PowerShell, always enclose element refs in single quotes (e.g. `'@s8f3k2p9:e12'`) to prevent PowerShell from interpreting `@token` as the reserved splatting operator. The `agent-desk` bridge normalizes both bare `@ref` and single-quoted `'@ref'`, cleanly stripping outer quotes without producing double-single quotes (`''@ref''`).
- **Standard Win32 Argument Escaping:** Arguments containing whitespace, double quotes, or trailing backslashes are automatically escaped per standard Win32 `CommandLineToArgvW` rules. Multi-word arguments (e.g. `agent-desk set-value '@ref' "Hello World"`) are preserved as single tokens without accidental splitting.
- **Deadlock-Free Pipe Draining:** Output from large accessibility snapshots is asynchronously read from anonymous pipes before process termination, preventing buffer capacity deadlocks on large trees.
- **Exit Code Propagation:** Child process exit codes are captured via `GetExitCodeProcess` and propagated directly to `$LASTEXITCODE` in PowerShell and `%ERRORLEVEL%` in CMD.

## Agent Macro Engine (`agent-macro.ps1`)

To reduce multi-step LLM back-and-forth round trips, use high-level compound macros provided by `agent-macro.ps1`:
```powershell
# Dot-source the macro engine from your local repository or tools folder:
. .\bin\agent-macro.ps1
# Or from $env:USERPROFILE:
. (Join-Path $env:USERPROFILE "Tools\agent-desktop-bridge\agent-macro.ps1")

# 1. Snapshot an app directly (interactive + compact)
Snapshot-App -App "explorer.exe"

# 2. Find and click a button in one atomic call
Find-And-Click -App "explorer.exe" -Name "Search" -Role "button"

# 3. Locate textfield and set its value with verification
Set-AppField -App "explorer.exe" -FieldName "Search Home" -Value "my-query"

# 4. Wait for an app window to appear
Wait-AppWindow -Title "File Explorer" -TimeoutMs 15000
```

Direct script invocation with subcommands is also supported:
```powershell
& (Join-Path $env:USERPROFILE "Tools\agent-desktop-bridge\agent-macro.ps1") snapshot "explorer.exe"
& (Join-Path $env:USERPROFILE "Tools\agent-desktop-bridge\agent-macro.ps1") find-click "explorer.exe" "Search" "button"
& (Join-Path $env:USERPROFILE "Tools\agent-desktop-bridge\agent-macro.ps1") set-field "explorer.exe" "Search Home" "my-query"
& (Join-Path $env:USERPROFILE "Tools\agent-desktop-bridge\agent-macro.ps1") wait-window "File Explorer" 15000
```

## First Contact

- **Quote every ref in PowerShell.** PowerShell reads a bare `@token` as its
  splatting operator and deletes the argument before the binary sees it, so
  `set-value @s8f3k2p9:e1 hi` fails `INVALID_ARGS`. Write
  `set-value '@s8f3k2p9:e1' hi`. cmd.exe and bash need no quoting.
- **A window behind another window is drivable in the background with ZERO focus change.**
  Every element of a minimized window reports `offscreen` and ref actions
  fail. If a window is behind another (`minimized: false`), run headless UIA
  actions directly (`snapshot`, `click`, `set-value`, `select`, `mouse-click --xy`)
  and NEVER call `focus-window`, `--headed`, or `maximize`. If minimized, run
  `agent-macro.ps1 ensure-bg "<app>"` to wake it behind the active window
  (`SW_SHOWNOACTIVATE` + `SWP_NOACTIVATE`) without stealing focus.
- **Zero console flashes (`CREATE_NO_WINDOW`):** Both `agent-desktop` and
  `agent-desk` shims spawn the native binary with `CREATE_NO_WINDOW` + `SW_HIDE`
  on `WinSta0\default` so background automation never pops console windows.
- **No permission dialog exists.** `permissions` reports `automation` as
  `not_required`. Elevation boundaries are the only access control.
- **Chromium and Electron apps read thin before they settle.** Pass a longer
  `--timeout-ms` to `snapshot` instead of concluding the tree is empty.
- **Blocked shortcuts.** `alt+f4`, `win+l`, `win+d`, `alt+tab`, `win+r`,
  `win+x`, `win+e`, `ctrl+shift+esc` and their modifier supersets are refused
  without `--force`. In combos, `cmd` and `meta` are the Windows key, so
  `meta+c` is a shell shortcut. Write `ctrl+c` to copy.
- **`type` needs `--headed`.** It is keystroke synthesis through `SendInput`,
  so a strict-headless `type` returns `POLICY_DENIED`. Use `set-value`, or pass
  `--headed`. It ends `delivered_unverified` (`verification_scope:
  "unavailable"`) when the field exposes no readable Text selection, and can
  verify when one is readable: confirm with a fresh `get`.
- **`press --app` writes to the foreground queue** with no per-process
  targeting. A headless press to a non-frontmost app fails closed. A
  non-interactive caller (service, scheduled task, CI job) gets
  `delivered_unverified`.
- **`launch` takes an absolute path or a bare name** under System32 or the
  Windows directory, with or without `.exe` (`notepad` or `notepad.exe`), not
  a display name. Use `list-apps` to find a running app.
- **Notifications:** `list-notifications` with the Action Center closed needs
  `--headed`. Single-item `dismiss-notification` and `notification-action` need
  `--headed` and `--expected-app` or `--expected-title` for the entry at INDEX.
- **Surfaces:** an open or context menu is the `menu` surface. Windows does
  not advertise a `menubar` surface.
- **Commands that raise shell chrome take the foreground.** Strict headless
  refuses them with `POLICY_DENIED` before anything is raised.
- **Stateful actions run once, then verify by re-reading.** `delivered_verified`
  means the readback matched. `ACTION_FAILED` with
  `details.kind: "post_action_verification"` means the action landed but the
  readback differs: read `details.post_state` and do not retry. A `set-value`
  the app reformats reads as failed. See `references/troubleshooting.md`.
- **Unsigned binary warnings are expected.** See `references/troubleshooting.md`.

## What differs on Windows

- **In v1.4.1+, `mouse-click --xy` runs headlessly via UIA** (zero cursor move and zero focus change for plain clicks). Pass `--headed` ONLY when physical drag, right-click context menu, `double-click`, `triple-click`, `focus`, or keystroke `type` are strictly necessary.
- A ref resolves only when it was the only element in the window its snapshot captured with its role, native id, name and description, and exactly one live element still matches. Uniqueness counts the whole window, not the shallow tree a `--skeleton` or `--max-depth` snapshot presents, so a twin below the cut still refuses the ref. Identical twins, such as several identical `Delete` buttons, are refused with `AMBIGUOUS_TARGET`, `details.kind: identity_not_unique`, before anything reaches the app; a live second match is `saved_ref_ambiguous`, and a removed element is `STALE_REF`, `saved_ref_absent`. Take a fresh snapshot after a list changes, and use `--headed mouse-click --xy` when you must pick one of two identical controls.
- The cursor overlay plays its per-action travel only for headless semantic actions. A `--headed` action moves the real cursor instead.

## References

- `references/shell-and-overlay.md`: open it for `open-system-surface`, tray
  and taskbar surfaces, notifications, the cursor overlay, hosted (UWP) window
  identity and menu detection coverage.
- `references/permissions-and-elevation.md`: integrity levels, UIPI, blocked
  combos, protected processes, the cross-process interaction lease.
- `references/chromium-and-electron.md`: settle timing, covered-window hazard,
  WPF wrong-provider trap, unnamed web content.
- `references/troubleshooting.md`: symptom-to-cause map, action verification
  outcomes, saving a document headless, install warnings.

Read any file from the binary:
`agent-desktop skills get agent-desktop-windows references/troubleshooting.md`.
