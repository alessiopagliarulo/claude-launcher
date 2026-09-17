# Claude Launcher

> **Archived (2026-09-17).** No longer maintained. I moved to a WezTerm + tmux setup, which replaces this launcher. The code stays here as-is.

A single-file bash control panel for running many **Claude Code** sessions side by side on macOS.

Open your projects by number and each one gets its own Terminal window running `claude` — automatically titled, automatically tiled into a grid sized to your real display geometry, and spread across your external monitors when you have them. The launcher stays running as a REPL, so the grid re-flows every time you open, close, or move something.

```
  Claude Launcher ────────────────────────────────────────────

   PROJECTS                          OPEN WINDOWS
    1  content-platform               ⬢ content-platform    [1]
    2  data-pipeline                  ⬢ data-pipeline       [2]
    3  supply-chain                   ⬢ notes               [4]
    4  notes
    5  website

   open  1 2 3      close <n>     tile        send main|1|2
   new <name>       add <path>    del <n>     adopt   sweep
   refresh          menu          ref         exit    exit all

  >
```

**1,600 lines of bash, AppleScript and JXA against the macOS window server.** Most of the interesting work is not the menu — it is everything the platform does wrong underneath it. See [docs/INTERNALS.md](docs/INTERNALS.md).

---

## What it does

| | |
|---|---|
| **Opens projects in parallel** | Type `1 2 3` and three Terminal windows open, each `cd`'d into its project with `claude` running, each titled `⬢ project-name` so the title survives Claude's full-screen TUI. |
| **Tiles them automatically** | A near-square grid computed from `NSScreen` geometry — the real visible frame, accounting for the menu bar, the notch, and the Dock. A short last row stretches to fill instead of leaving a gap. |
| **Spans multiple monitors** | Windows are divided across your displays, remainder-first. `send 1` moves the whole fleet to the leftmost monitor and makes it the default for future windows. |
| **Adopts windows you opened yourself** | `adopt` scans every Terminal window's tty for a live `claude` process and pulls it into the grid. |
| **Sweeps up the dead** | macOS restores Terminal windows at login without their sessions. `sweep` finds those husks by title and closes them, without touching unrelated shells. |
| **Stays out of your way** | It is a persistent REPL, not a one-shot script. `menu` toggles whether its own window takes a grid cell. |

---

## Install

macOS won't let you double-click an unsigned `.command` the first time, so the reliable path is to run the installer through `bash` — which Gatekeeper doesn't gate:

1. Clone or download this repo.
2. Open Terminal and type `bash ` — **with a trailing space**, don't press Return yet.
3. Drag `Install Claude Launcher.command` onto the Terminal window. The path auto-fills.
4. Press Return, and answer two prompts (Return accepts the defaults):
   - where your projects live — default `~/Documents/Claude Projects`
   - whether to skip Claude's per-action permission prompts — default yes

The installer copies the engine to `~/.claude-launcher/`, writes `~/.config/claude-launcher.conf`, adds a `claude-all` shell alias, and builds an ad-hoc-signed `Claude Launcher.app` in `/Applications` (falling back to `~/Applications`). It is idempotent — re-run it any time.

Then grant permissions, **and quit Terminal with ⌘Q and reopen it** (macOS only applies these on relaunch):

- **Accessibility** → System Settings ▸ Privacy & Security ▸ Accessibility ▸ Terminal. Without it, window moves silently do nothing.
- **Automation** → click OK on the one-time "Terminal wants to control System Events" prompt.
- **Full Disk Access** → not needed by the launcher, but Claude Code needs it to read files under `~/Documents`.

**Run it** from Spotlight ("Claude Launcher"), by typing `claude-all`, or by double-clicking `~/.claude-launcher/claude-launch.command`.

**Uninstall** with `Uninstall.command`, run the same `bash `-and-drag way. It removes the app, the engine, the config and the alias, and deliberately leaves your project folders and your saved project list alone.

---

## Commands

| Command | Aliases | What it does |
|---|---|---|
| `1 2 3` | `open …`, `o …` | Open those projects, then re-tile |
| `base` | `root`, `projects` | Open Claude in the projects folder itself |
| `new <name>` | `create`, `n` | Create a project folder, then offer to open it |
| `add <path>` | `addproj`, `+` | Add an existing folder to the list |
| `del <n>` | `delete`, `rm`, `remove`, `-` | Remove a project from the list (it won't be offered again) |
| `refresh` | `sync` | Prune vanished folders, and ask about each new folder in the base folder — no means never ask again |
| `close <n>` | `c <n>` | Close one window (kills `claude` first, so no "terminate?" sheet) |
| `adopt` | `scan`, `detect`, `register` | Register Claude windows you opened by hand |
| `tile` | `t`, `retile` | Re-tile everything |
| `send <main\|1\|2\|N>` | `s <…>` | Move the fleet to a monitor, and make it the default |
| `menu` | `m` | Toggle whether the launcher's own window joins the grid |
| `ref` | `reference`, `panel` | Reopen the reference panel; `ref off` hides it and gives the strip back |
| `sweep` | `cleanup` | Close leftover windows whose `claude` already died |
| `exit` | `quit`, `q` | Close all Claude windows; launcher stays running |
| `exit all` | | Close everything and quit the launcher |
| `help` | `h`, `?`, blank line | Show the menu |

Displays are numbered left to right, so `send 1` is always the leftmost screen. `main` is the display at the macOS origin — which, on a three-monitor desk, may well be the one in the middle. See [docs/MULTI-MONITOR.md](docs/MULTI-MONITOR.md).

---

## How it works

```
Claude Launcher.app  ──open──▶  claude-launch.command  ──▶  Terminal window
   (osacompile applet)              (bash REPL)                  │
                                         │                       │
                                         ├── osascript ──────────┤  AppleScript:
                                         │                       │  open, title, close
                                         │                       │
                                         └── osascript -l JavaScript
                                                                 │  JXA + AppKit:
                                                                 └─ NSScreen geometry
```

The app bundle's entire body is `do shell script "open " & quoted form of launcherPath` — deliberately *not* `tell application "Terminal"`, which would trigger an Automation consent prompt just to open a window.

**Tiling** reads each display's `frame` and `visibleFrame` from `NSScreen` via JXA, converts Cocoa's bottom-left origin to screen coordinates (`T = H0 - (y + h)`), splits `n` windows across `T` displays remainder-first, and lays out each display as `cols = ceil(sqrt(k))`. It emits a plain-text plan — one `winID L T W H` line per window — which the bash side applies through the Accessibility API. `AXPosition`/`AXSize` rather than Terminal's own `set bounds`, because `set bounds` cannot move a window to another display and misreports coordinates across mixed Retina setups.

**Closing** a window enumerates the processes on its tty with `ps -t`, sends `TERM` then `KILL`, then waits for Terminal itself to report the tab drained before issuing `close`. Killing first is what suppresses the "terminate the running process?" sheet; waiting is what stops the close from silently failing.

### A few things macOS gets wrong

A representative sample — the full set is in [docs/INTERNALS.md](docs/INTERNALS.md).

- **`exists window id X` lies.** After a *successful* close, Terminal keeps a zero-tab, invisible husk in its AppleScript window list. The old verification treated every success as a failure and logged it as one for months. It now classifies three states — `gone`, `husk`, `stuck` — and only escalates a window that is still visible *with* a live tab.

- **A dangling reference kills the entire script.** `repeat with w in windows` races against a window closing mid-loop; the reference dangles, AppleScript throws −1728, and the whole script dies — so nothing gets adopted, tiled or pruned, with no error surfaced anywhere. Every AppleScript block here takes one atomic `id of every window` snapshot and then works with plain integers.

- **`$.NSScreen.screens.count` returns the string `"1"`.** So `D === 1` is never true, the single-display branch silently never ran, and nothing tiled on a laptop with no monitors attached. One `parseInt` fixed it.

- **A fallback that had never once executed.** The System Events close fallback looked windows up by `AXWindowNumber`, an attribute Terminal leaves empty on every window. It matched nothing, did nothing, and reported nothing. It now matches on title, raises, and clicks the close button.

- **Two different kinds of ghost window.** One is a tab-less husk that can't be fronted and whose `close` silently no-ops. The other has a live tab but a dead shell — indistinguishable from a real window by `exists` or tab count, so it accumulated invisibly, inflated the grid, and got fronted and resized on every single tile.

---

## Requirements

- macOS with the built-in **Terminal.app** (not iTerm — every automation path is `tell application "Terminal"`)
- Stock `/bin/bash` **3.2** — the engine is written to that constraint, no bash 4+ syntax, no associative arrays
- **Claude Code** installed, signed in once, and on the login-shell `PATH`
- Accessibility + Automation permissions for Terminal
- Everything else is a macOS built-in: `osascript`, `osacompile`, `codesign`, `ps`, `lsof`, `awk`, `sed`

---

## When something breaks

Run the health check — `bash ` and drag `Diagnose.command` onto the Terminal window. It runs nine read-only probes and prints a `FIX:` line under every failure.

Or hand it to Claude Code itself. [docs/DEBUG-WITH-CLAUDE.md](docs/DEBUG-WITH-CLAUDE.md) is written for an LLM rather than a human — labelled failure modes, copy-pasteable repairs, and a "macOS facts worth not re-deriving" section. Open Claude Code in this folder and say:

> read DEBUG-WITH-CLAUDE.md and fix my Claude Launcher install

---

## Layout

```
claude-launch.command             the engine — REPL, tiling, window lifecycle
Install Claude Launcher.command   idempotent installer; builds and signs the .app
Diagnose.command                  nine read-only health probes with fixes
Uninstall.command                 removes the app, engine, config and alias
claude-launch-projects.example.txt  example project list
docs/INTERNALS.md                 architecture and the macOS bugs worked around
docs/MULTI-MONITOR.md             display numbering and the send command
docs/DEBUG-WITH-CLAUDE.md         repair guide written for an LLM
```

Your real project list lives at `~/.claude-launch-projects.txt` and is not tracked here. New folders in the base folder are never added on their own — the launcher mentions them at startup, and `refresh` asks. Folders you decline or `del` are remembered in `~/.claude-launch-ignore.txt`.

## License

MIT — see [LICENSE](LICENSE).
