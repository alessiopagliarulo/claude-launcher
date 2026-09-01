# Debugging the Claude Launcher — instructions for Claude Code

**You are Claude Code, running on the user's Mac. Their "Claude Launcher" isn't
working and they've asked you to fix it. This document gives you the complete
architecture and every known failure mode with exact repairs. Assume you have no
prior context — everything you need is here.**

Start by running the diagnostic and reading its output; it prints the absolute
paths and a PASS/FAIL for each component:

```bash
# from the repository root (this doc lives in docs/):
bash ./Diagnose.command
```

Then map each `✗ FAIL` / `! WARN` to the matching section below. Most fixes are a
single command. When in doubt, the safest catch-all is **re-running the
installer** (see *Reinstall / repair* at the end) — it is idempotent.

---

## What this system is

A bash "control panel" that opens each of the user's project folders in its own
**Terminal** window running `claude`, then auto-tiles those windows into a grid
across the display(s). It is macOS + **Terminal.app** specific (not iTerm).

## File map (where everything lives)

| Path | Role |
|---|---|
| `~/.claude-launcher/claude-launch.command` | **The engine** — the actual launcher script (a bash REPL). |
| `~/.config/claude-launcher.conf` | Settings: `CLAUDE_LAUNCH_BASE` (projects folder), `CLAUDE_LAUNCH_CMD` (command run per window). Sourced by the engine at startup. |
| `~/.claude-launch-projects.txt` | Saved project list, one path per line. Seeded on first run from subfolders of `CLAUDE_LAUNCH_BASE`. |
| `~/.claude-launch-debug.log` | Append-only log of stray signals / odd exits. |
| `/Applications/Claude Launcher.app` (or `~/Applications/...`) | GUI wrapper: an `osacompile` applet whose only job is `do shell script "open <engine path>"`. |

## How a launch flows (so you can reason about breaks)

1. User opens the **app** (or runs `claude-all`, or double-clicks the engine).
2. The app runs `open ~/.claude-launcher/claude-launch.command` → Terminal opens
   a window and runs the engine.
3. The engine sources the conf, loads the project list, checks Accessibility,
   shows a menu, and waits for commands (`1 2 3`, `new`, `tile`, `close`, `exit`).
4. Opening projects (`open_projects`) runs, per folder, an AppleScript:
   `do script "cd <folder> && <CLAUDE_LAUNCH_CMD>"` in a new Terminal window.
5. Tiling (`retile`) reads real per-display geometry from **NSScreen** (JXA),
   computes a grid, then for each window drops it out of fullscreen and sets its
   **Accessibility** `position`/`size`.

Breaks almost always fall into: (A) the app won't launch, (B) windows open but
`claude` fails, or (C) windows open but won't tile. Map symptoms below.

---

## Failure modes → fixes

### A1. App says **"is damaged / can't be opened"**, or won't open at all
Cause: the app's code signature is invalid. `osacompile` ad-hoc-signs the app,
but the installer swaps in a custom icon afterward, which breaks the seal unless
re-signed. **Apple Silicon enforces signatures and refuses to launch.**
```bash
APP="/Applications/Claude Launcher.app"; [ -d "$APP" ] || APP="$HOME/Applications/Claude Launcher.app"
codesign --verify --verbose "$APP"            # diagnose: "a sealed resource is missing or invalid"
codesign --force --sign - "$APP"              # FIX: re-sign ad-hoc
codesign --verify "$APP" && echo "now valid"  # expect: satisfies its Designated Requirement
```

### A2. App / installer / engine **blocked as "from an unidentified developer"**
Cause: `com.apple.quarantine` from being downloaded. Modern macOS (Sequoia 15+)
removed the easy right-click→Open bypass.
```bash
# Clear quarantine on whatever is blocked:
xattr -dr com.apple.quarantine ~/.claude-launcher/claude-launch.command
xattr -dr com.apple.quarantine "/Applications/Claude Launcher.app" 2>/dev/null
xattr -dr com.apple.quarantine "$HOME/Applications/Claude Launcher.app" 2>/dev/null
```
Note: running any script via `bash <file>` is **not** gated by Gatekeeper — that
is why the installer is launched that way. Locally-built apps have no quarantine.

### A3. Launching the app **does nothing** (no Terminal window appears)
Cause: the app points at an engine path that doesn't exist (e.g. moved/renamed),
or the engine is missing.
```bash
APP="/Applications/Claude Launcher.app"; [ -d "$APP" ] || APP="$HOME/Applications/Claude Launcher.app"
osadecompile "$APP/Contents/Resources/Scripts/main.scpt" | grep launcherPath   # what it opens
ls -l ~/.claude-launcher/claude-launch.command                                  # does that exist?
```
FIX: re-run the installer (rebuilds the app pointing at `~/.claude-launcher/...`).

### B1. Opened windows show **"claude: command not found"**
Cause: Claude Code isn't installed, or isn't on the **login shell** PATH (the
engine opens login shells), or the user never signed in.
```bash
/bin/zsh -lc 'command -v claude && claude --version'   # must succeed in a LOGIN shell
```
FIX: `curl -fsSL https://claude.ai/install.sh | bash`, then run `claude` once in
a normal Terminal window and complete sign-in. Ensure the installer's PATH export
(usually adding `~/.local/bin`) is in `~/.zprofile` or `~/.zshrc`.

### B2. Every window asks permission prompts (or you want to STOP it skipping them)
The per-window command is `CLAUDE_LAUNCH_CMD` in `~/.config/claude-launcher.conf`.
Default `claude --dangerously-skip-permissions`. To keep prompts on, set it to
`claude`. Edit the conf; it applies next launch.

### C1. Windows open but **don't move/tile at all**
Cause: Terminal lacks **Accessibility** permission (tiling uses the AX
`position`/`size` attributes; without permission they silently no-op).
Diagnose:
```bash
osascript -e 'tell application "System Events" to tell process "Terminal" to get position of window 1'
```
If that errors, FIX: **System Settings ▸ Privacy & Security ▸ Accessibility ▸
enable Terminal**, then **quit and reopen Terminal**. (First tile may also raise a
one-time "Terminal wants to control System Events" prompt — click OK.)

### C2. A new window opens **fullscreen and "takes over the screen"**, can't be moved
Native macOS fullscreen windows live in their own Space and can't be positioned.
The engine drops them out of fullscreen first (sets AX attribute `AXFullScreen` to
false). If one is stuck, it's almost always C1 (Accessibility not granted). Grant
it, then run `tile` in the launcher.

### C3. Tiling goes to the **wrong monitor**, or nothing on a single display
Design rule: **1 display → tile across it; >1 display → tile across the EXTERNAL
(non-main) displays only**, leaving the laptop screen free. Geometry is read from
`NSScreen` `visibleFrame`, converting Cocoa bottom-left coords to top-left via
`T = primaryHeight - (cocoaY + h)`.
- If **single-display tiles nothing**: check the engine's JXA still has
  `D = parseInt(screens.count, 10)`. `$.NSScreen.screens.count` returns the STRING
  `"1"`, so a strict `D === 1` is always false and the single-display branch is
  skipped. (Shipped engine already fixes this — only a concern if someone edited it.)
- `Terminal`'s own `set bounds` **cannot** move a window to another display and is
  unreliable across Retina/non-Retina — that's why the engine uses AX
  `position`/`size`, which cross displays cleanly. Don't "fix" it back to bounds.

### C4. Closing a window pops **"terminate the running process?"**
The engine kills the PIDs on the window's tty *before* closing (no live process →
no prompt). `pkill -t` is unreliable on macOS; it enumerates with `ps -t <tty>`
and kills those PIDs. If doing this by hand: `ps -t ttysNNN -o pid=` then
`kill -9` them, then close.

### D1. The launcher menu **"stops running but the window stays open"**
Window juggling can deliver a stray `SIGHUP`/`SIGTERM`/`SIGPIPE`; the engine traps
those (logs + continues) and won't quit on an incidental failed `read`. Check
`~/.claude-launch-debug.log` for what happened. Quit is only via `exit` / `exit all`.

---

## Reinstall / repair (the catch-all)

The installer is idempotent and fixes most of the above in one shot — it
reinstalls the engine (clearing quarantine), rewrites the conf, refreshes the
alias, and rebuilds **and re-signs** the app. Run it the Gatekeeper-proof way:
```bash
bash "<this folder>/Install Claude Launcher.command"
```
(`<this folder>` is wherever the package was unzipped — the same folder as this
file. If you don't know it, `find ~ -name 'Install Claude Launcher.command' 2>/dev/null`.)

## Full reset (start clean)

```bash
bash "<this folder>/Uninstall.command"     # removes app, engine, conf, alias (keeps project folders)
bash "<this folder>/Install Claude Launcher.command"
```

## Verifying a fix worked

```bash
bash "<this folder>/Diagnose.command"      # should be all PASS (claude+Accessibility require those grants)
```
To confirm the live chain end-to-end: open the app, type a project number to open
a window, then `tile`. Windows should arrange into a grid. `exit all` closes
everything and quits the launcher.

## macOS facts worth not re-deriving

- **Gatekeeper**: gates LaunchServices "open" of *quarantined* apps/executables,
  not `bash <script>`. `curl`-downloaded files aren't quarantined. Locally built
  (`osacompile`) apps aren't quarantined.
- **Signing**: Apple Silicon requires a valid (at least ad-hoc, `--sign -`)
  signature to launch; editing anything inside a signed `.app` invalidates the
  seal → re-sign.
- **Displays**: `Finder`'s "bounds of window of desktop" spans ALL displays — do
  not use it. Use `NSScreen.visibleFrame` (accounts for Dock/notch/menu bar).
- **Window moves**: AX `position`/`size` (System Events) cross displays; Terminal
  `set bounds` does not.
