# Multi-Monitor Tiling

Reference for how the launcher addresses displays, what the `send` and `tile`
commands do, and what space is reserved on each screen.

For the coordinate math and the AppleScript/Accessibility mechanics behind this,
see [INTERNALS.md](INTERNALS.md) §3–§4.

---

## Commands

```
tile              re-tile every managed window using automatic display selection
send main         move all windows to the display at the macOS origin, tile there
send 1            move all windows to the leftmost display, tile there
send 2            second display from the left
send N            Nth display from the left
menu              toggle whether the launcher's own window takes a grid cell
```

`send` does two things: it re-tiles every currently managed window onto the named
display, and it records that display as the **priority monitor**. Every window
opened afterwards — via `1 2 3`, `new`, or `base` — is tiled there too, until
another `send` changes it.

The priority monitor persists across launcher restarts in
`~/.claude-launch-monitor-state`. It is not shown in the menu and there is no
command to clear it; `send` somewhere else, or delete that file.

`tile` does not set a priority. It re-flows using the automatic rule below.

---

## How display numbering works

Displays are sorted **left to right by their x position** on the desktop, and
numbered from 1. Numbering covers every connected display — the built-in laptop
screen is not excluded.

- `1` is the leftmost display overall. On a laptop sitting to the left of an
  external monitor, `1` is the laptop screen.
- `main` is the display that macOS places at the origin `(0,0)`. That is the one
  carrying the menu bar in System Settings ▸ Displays ▸ Arrange, and it is set
  there, independently of physical position.

**`main` is not a separate numbering track.** It is one of the numbered displays,
and it does not have to be number 1. In a three-display arrangement with the main
display in the middle, `send main` and `send 2` target the same screen — `main`
sits *between* `1` and the display to its right.

### Example: three displays, main in the middle

```
     Display 1              Display 2 (main)           Display 3
  ┌───────────────┐   ┌──────────────────────┐   ┌───────────────┐
  │               │   │▔▔▔▔▔ menu bar ▔▔▔▔▔▔│   │               │
  │    LEFT       │   │       CENTER         │   │    RIGHT      │
  │   external    │   │   macOS origin (0,0) │   │   external    │
  │               │   │                      │   │               │
  └───────────────┘   └──────────────────────┘   └───────────────┘
       send 1            send 2  ==  send main        send 3

  tile  →  displays 1 and 3 only (main is left free)
```

If the same three screens were arranged with the main display on the left, then
`send 1` and `send main` would be the same screen instead. The numbering follows
physical arrangement; `main` follows the macOS setting.

---

## `tile` — automatic display selection

`tile` picks its targets from the number of connected displays:

| Displays connected | Where windows are tiled |
|---|---|
| 1 | That display. |
| 2 or more | The **non-main** displays only. The main display is left free. |

The reasoning is the common laptop-plus-monitor case: the main display is usually
where everything else lives, so the fleet goes to the externals. When only one
display is connected, that rule would leave nowhere to tile, so the single display
is used.

If the main display is in the middle of three, `tile` uses the two outer displays
and leaves the centre alone. To use it, name it: `send main`.

## Grid layout

Windows are distributed across the target displays as evenly as possible — with
`n` windows and `T` targets, each display gets `floor(n/T)`, and the first `n mod T`
displays get one extra.

Within a display holding `k` windows, the grid is the nearest square:
`cols = ceil(sqrt(k))`, `rows = ceil(k/cols)`. A short final row stretches to fill
the full width rather than leaving a gap — four windows give a 2×2, five give a row
of three above a row of two half-width windows.

With `menu` enabled (the default), the launcher's own control window is folded into
the grid as one more cell, so it stays visible and usable instead of being buried.
`menu` toggles it back to free-floating.

---

## What the launcher reserves

Window rectangles come from each display's `NSScreen.visibleFrame`, with two
corrections:

**Menu bar and notch.** On the main display, `visibleFrame` already excludes the
menu bar and, on a MacBook display, the notch area — that value is used as-is. On
non-main displays macOS does not always subtract the menu bar it draws when
"Displays have separate Spaces" is on, so 25 points are reserved at the top
explicitly.

**Dock strip, on every display.** The Dock only reduces `visibleFrame` on the
display it is currently on, but it follows the cursor between displays. A window
tiled to another display's full height is fine until the mouse moves there and the
Dock slides over the bottom row. So the launcher measures the largest bottom gap
across all displays and reserves that strip on every one of them.

The consequence is a small, uniform empty band at the bottom of every display. That
is intentional — it is the Dock's landing zone.

**Reference panel strip, on the first target display.** Unlike the two above, this
one is vertical. `RESERVE_LEFT` (default 400 points, `0` disables) carves a column
off the **left edge of the first display the fleet tiles onto**, and a Terminal
window rendering `~/.claude-launch-reference.md` is placed in it (a personal
document, kept in `$HOME` alongside the other launcher state rather than in this
repo). Point `CLAUDE_LAUNCH_PANEL_DOC` at any markdown file to swap it. The
grid then divides only the width that remains, so terminals shift right and shrink
rather than sliding under the panel.

It is gated on the first *target* rather than on the main display on purpose: with
an external monitor attached, a bare `tile` deliberately skips the main display
(see "Automatic display selection" above), so a main-display gate would reserve a
column on a screen the fleet never tiles to.

The panel's own rectangle is emitted by the same layout pass that sizes the grid —
a `PANEL L T W H` line at the top of the plan — so the strip and the window that
fills it cannot drift apart.

Override the width per-session:

```bash
CLAUDE_LAUNCH_RESERVE_LEFT=320 claude-all   # narrower
CLAUDE_LAUNCH_RESERVE_LEFT=0   claude-all   # off, full-width tiling
```

or from inside the launcher with `ref` / `ref off`.

---

## Troubleshooting

**Windows move to the right display but don't resize.**
Accessibility permission. The launcher sets window size through System Events,
which fails silently without the grant. Enable **Terminal** under
System Settings ▸ Privacy & Security ▸ Accessibility, then quit Terminal with
Cmd-Q and relaunch. The launcher probes for this at startup and prints a warning
if it is missing.

**Nothing moves at all — no error.**
Most likely a stale priority monitor: a `send 3` saved while three displays were
attached, replayed now with fewer. The saved index resolves to a display that no
longer exists, which produces an empty layout plan and therefore no movement. Run
`tile` — the launcher validates the saved value against the live display count,
clears it when stale, and falls back to the display the control window is on.

If it persists, delete `~/.claude-launch-monitor-state` and try again.

**A monitor was plugged in or unplugged after the launcher started.**
Display geometry is read fresh on every tile, but the launcher does not watch for
configuration changes, so nothing re-flows on its own. Run `send` or `tile` again
and the new arrangement is picked up.

**`send 2` goes to the display I think of as the first external.**
Numbering includes the built-in screen. If the laptop is leftmost, it is `1` and
the first external is `2`. Check System Settings ▸ Displays ▸ Arrange to see the
left-to-right order macOS is using.

**A window is in a fullscreen Space.**
A window in native macOS fullscreen lives in its own Space and cannot be moved or
resized. The launcher drops it out of fullscreen before placing it, which takes
about a second per window because the Space transition is animated. If a window
does not move, check it is a real Terminal window and not a full-screen Space that
Mission Control is holding onto.

**Leftover windows are being tiled.**
Windows whose `claude` process has exited keep their old title and look like part
of the fleet. They are excluded from the grid automatically, but to close them out
entirely, run `sweep`.
