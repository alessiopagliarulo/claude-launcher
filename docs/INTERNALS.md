# Claude Launcher — Internals

`claude-launch.command` is a single 1,628-line bash script that opens one Terminal
window per project, runs `claude` in each, and tiles the result across every
connected display. There is no daemon, no compiled helper, and no dependency
outside what ships with macOS. Everything the script cannot do in bash it does by
shelling out to `osascript` — AppleScript for driving Terminal and the
Accessibility API, JXA for reading display geometry out of AppKit.

This document is the engineering record: how the pieces fit together, the macOS
behaviours that shaped them, and the bugs that were found and fixed along the way.
Line references are against the current `claude-launch.command`.

---

## 1. Architecture

### The launch chain

```
Claude Launcher.app          osacompile applet; its entire body is
  │                          `do shell script "open <engine path>"`
  ├─ open(1)                 hands the .command to LaunchServices
  │
  ├─ Terminal.app            opens a window, runs the .command as a login shell
  │
  └─ claude-launch.command   bash REPL — the control window
        │
        ├─ osascript (AppleScript) ─→ Terminal.app     open / close / title / tty
        ├─ osascript (AppleScript) ─→ System Events    position / size / fullscreen
        └─ osascript -l JavaScript ─→ AppKit NSScreen  display geometry
```

The applet deliberately uses `do shell script "open …"` rather than
`tell application "Terminal"`. Sending Apple events to Terminal from a signed
applet triggers an Automation-consent prompt on first launch; `open` does not,
because LaunchServices is doing the work rather than the applet.

The control window is a persistent REPL, not a one-shot script. It stays running
for the whole session so the grid can re-flow as windows come and go.

### Section map

| Lines | Group | Functions |
|---|---|---|
| 1–56 | Header, config sourcing, paths, `DEFAULT_PROJECTS` | `log_debug` (41) |
| 57–86 | List persistence | `seed_config_if_missing` (60), `load_projects` (70), `save_projects` (79) |
| 87–426 | Window state & lifecycle | `prune` (99), `open_projects` (181), `adopt_existing` (280), `find_orphan_windows` (356), `close_all_fleet_windows` (406) |
| 427–618 | Display model / monitor targeting | `get_display_info` (428), `get_displays_array` (463), `find_target_display` (470), `get_priority_monitor` (497), `set_priority_monitor` (505), `get_window_monitor` (512), `infer_target_monitor` (561) |
| 619–857 | Tiling engine | `retile` (620), `retile_to_display` (626–857, 232 lines) |
| 858–1021 | Closing / focus / quit | `focus_control` (860), `close_window_safely` (879), `win_close_state` (978), `close_control_and_exit` (1011) |
| 1022–1075 | Rendering | `show_projects` (1023), `show_windows` (1032), `show_menu` (1046) |
| 1076–1369 | Command handlers | `do_open` (1077), `do_open_base` (1118), `do_adopt` (1141), `do_close` (1154), `do_add` (1178), `do_new` (1201), `do_del` (1252), `sync_projects` (1285), `do_refresh` (1324), `do_send_to_monitor` (1344) |
| 1370–1421 | Permission probes | `check_accessibility` (1371), `check_full_disk_access` (1406) |
| 1423–1501 | Boot sequence | — |
| 1503–1628 | Main REPL | — |

`retile_to_display` is by far the largest function. It is long because window
placement is a pipeline with no natural seam: prune dead state, adopt untracked
windows, filter unhealthy ones, compute a plan in JXA, then apply each slot
through a separate AppleScript call. Splitting it would mean marshalling the same
window-id list through three more shell round-trips.

### State

Window state is two parallel indexed arrays, `WIN_IDS[]` and `WIN_PATHS[]`, kept
in step by index (line 88). Orphaned windows — ones that look like Claude windows
but have no live `claude` process — live in a separate pair, `ORPHAN_IDS[]` /
`ORPHAN_NAMES[]` (line 355), so that the sweep can act on them without them ever
entering the tiling grid.

Persistent state is three plain files:

| Path | Contents |
|---|---|
| `~/.claude-launch-projects.txt` | Project list, one absolute path per line |
| `~/.claude-launch-monitor-state` | The last `send` target, i.e. the sticky monitor |
| `~/.claude-launch-debug.log` | Append-only log of stray signals and odd exits |
| `~/.config/claude-launcher.conf` | `CLAUDE_LAUNCH_BASE`, `CLAUDE_LAUNCH_CMD` (written by the installer) |

---

## 2. The automation surface

There are 24 `osascript` call sites in the script: 20 AppleScript blocks driving
`application "Terminal"` and `application "System Events"`, and 4
`osascript -l JavaScript` (JXA) blocks that `ObjC.import('AppKit')` to read
`NSScreen`. One of the 20 is nested — it lives inside the string that
`close_control_and_exit` hands to AppleScript's `do shell script` (line 1015).

The JXA blocks are at lines 429, 474, 540 and 703. AppleScript handles anything
that talks to an application; JXA is used only where a real Cocoa API is needed,
because AppleScript cannot see `NSScreen` and Terminal's own window geometry is
not trustworthy across displays (§3, §4).

Data crosses the boundary as `argv`, not as interpolated text:

```bash
osascript - "$CLAUDE_CMD" "${paths[@]}" > "$_tmp" <<'OSA'
on run argv
  set claudeCmd to item 1 of argv
  ...
```

The heredoc delimiter is quoted (`<<'OSA'`), so bash performs no expansion inside
the script body at all; every value arrives through `argv` and is re-quoted on the
way back out to the shell with AppleScript's own `quoted form of` (line 207, 210).
Project paths, the per-window command and window-id lists all travel this way.

A handful of small blocks do use an unquoted heredoc and interpolate directly —
`close (every window whose id is $wid)`, `tty of selected tab of window id $wid`,
the tty comparison at line 1454. Those carry only integers and a `ttysNNN` device
name, both of which the script has already validated or generated itself. The one
exception is noted under Known limitations.

Results come back as newline-delimited plain text. AppleScript builds a list and
joins it:

```applescript
set AppleScript's text item delimiters to linefeed
return out as text
```

and bash reads it with `while IFS=' ' read -r …`. Larger payloads (the tiling
plan, the id/tty table) are written to a `mktemp` file rather than captured in a
command substitution, which keeps the parsing loop in the current shell — see
§5 for why that matters.

---

## 3. The display model and grid math

### Coordinate conversion

Cocoa's screen coordinates are bottom-left origin with +y upward. The
Accessibility API — which is what actually moves windows — is top-left origin with
+y downward. Every rectangle read from `NSScreen` therefore has to be flipped
against the height of the *first* screen, which is the one that defines the global
origin:

```javascript
var H0 = screens.objectAtIndex(0).frame.size.height;
var fT = H0 - (fr.origin.y + fr.size.height);   // frame top, AX space
var vT = H0 - (v.origin.y + v.size.height);     // visibleFrame top
var vB = H0 - v.origin.y;                       // visibleFrame bottom
```

(lines 730–735). Using `H0` rather than each screen's own height is the point: a
single flip datum keeps all displays in one continuous top-left space, which is
what makes cross-display placement work at all.

### Identifying displays

```javascript
var isMain = (fr.origin.x === 0 && fr.origin.y === 0);
```

The main display is the one sitting at the global origin — that is the definition
macOS itself uses, and it is not necessarily the leftmost display. The list is
then sorted by x position:

```javascript
displays.sort(function(a, b){ return a.posX - b.posX; });
```

so user-facing numbering (`send 1`, `send 2`) is purely spatial: `1` is the
leftmost display on the desktop, whatever it is. `main` is addressed separately by
the `isMain` flag, and on a three-display arrangement `main` can sit *between*
`1` and `2`. See [MULTI-MONITOR.md](MULTI-MONITOR.md).

### Reserved space

Two corrections are applied on top of `visibleFrame`:

**Menu bar on non-main displays.** With "Displays have separate Spaces" enabled,
macOS draws a menu bar on every display, but `visibleFrame` does not always
subtract it on the secondary ones. `EXT_MENUBAR = 25` points are reserved
explicitly (line 716):

```javascript
var T = isMain ? vT : Math.max(vT, fT + EXT_MENUBAR);
```

The main display keeps its own `visibleFrame` top, because that already accounts
for the notch on a MacBook display, which is taller than 25 points.

**The Dock, on every display.** The Dock only carves space out of `visibleFrame`
of the display it is *currently* on — but it migrates to whichever display holds
the cursor. A window tiled to another display's full height is fine until the
user moves the mouse there, at which point the Dock slides over the bottom row.
So the largest bottom gap across all displays is measured once and reserved
everywhere (lines 722–737):

```javascript
var dockGap = 0;
for (var i = 0; i < D; i++) {
  var s0 = screens.objectAtIndex(i);
  var g = s0.visibleFrame.origin.y - s0.frame.origin.y;
  if (g > dockGap) dockGap = g;
}
...
var vB = H0 - Math.max(v.origin.y, fr.origin.y + dockGap);
```

### Grid

Given `n` windows and `T` target displays (line 758 onward):

```
base = floor(n / T)
rem  = n mod T
counts[i] = base + (i < rem ? 1 : 0)      // first `rem` displays get one extra
```

Then per display with `k` windows:

```
cols  = ceil(sqrt(k))
rows  = ceil(k / cols)
cellH = displayHeight / rows

per row:
  inRow = min(cols, k - row*cols)         // short last row
  cellW = displayWidth / inRow
```

Recomputing `cellW` per row from `inRow` rather than from `cols` is what makes a
short final row stretch to fill the display instead of leaving a gap. Five windows
on one display gives `cols=3, rows=2` → a row of three and a row of two, and the
two are half-width each, not third-width.

Target selection (lines 743–757): an explicit `send` target resolves to exactly
one display; with no target, the rule is *all displays if there is only one, the
non-main displays otherwise* — so on a laptop plus externals, the laptop screen is
left alone.

The output of this block is not a data structure; it is a plain-text plan, one
line per window:

```
winID L T W H
```

written to a `mktemp` file that the bash side then reads line by line. Keeping the
plan as text means the geometry computation is fully separable from applying it,
and is trivially inspectable when something places wrong.

---

## 4. Applying a slot

Each line of the plan gets its own AppleScript invocation (line 791). The sequence
is deliberate:

1. **Re-check the tab count.** `retile_to_display` already filtered unhealthy
   windows, but a window can die in the gap between the filter and this call, so
   `count of tabs` is checked again and the block returns early on 0.

2. **Front the window and capture its name.**
   ```applescript
   set frontmost of window id theID to true
   set wname to name of window id theID
   set fronted to true
   ```

3. **Bail if fronting failed** (line 823). This matters more than it looks — see
   the bug notes below.

4. **Poll until the fronted window really is `window 1`.** System Events addresses
   windows by z-order, and focus changes are asynchronous:
   ```applescript
   repeat 20 times
     try
       if (title of window 1) is wname then exit repeat
     end try
     delay 0.05
   end repeat
   ```
   Up to one second, in 50 ms steps.

5. **Drop out of native fullscreen.** A window in a fullscreen Space cannot be
   moved or resized at all. `AXFullScreen` is set to false and followed by
   `delay 1.0` — the Space transition is animated and the window's frame is not
   settled until it finishes.

6. **Set position and size, wait 100 ms, then set both again.**
   ```applescript
   set position of window 1 to {L, T}
   set size of window 1 to {W, H}
   delay 0.1
   set position of window 1 to {L, T}
   set size of window 1 to {W, H}
   ```
   The repeat is not superstition. When a window crosses to another display, the
   first `set size` is evaluated while the window still belongs to the old screen
   and gets clamped to that screen's bounds; the position change then completes
   and the second pass applies the intended size on the correct display.

**Why Accessibility instead of Terminal's own `set bounds`:** Terminal's `bounds`
property refuses to move a window to a different display — it clamps the rectangle
to the window's current screen — and it reports points inconsistently across a
mixed Retina / non-Retina arrangement. The Accessibility `position` and `size`
attributes operate in the global top-left space described in §3 and move cleanly
between displays. The cost is that Accessibility requires an explicit user grant,
which is why `check_accessibility` exists (§8).

---

## 5. Process detection and clean shutdown

### Detecting Claude windows

`adopt_existing` (line 280) finds Terminal windows running `claude` that the
launcher did not open. Detection is by process, not by title:

```bash
tname="${tt##*/}"
cpid=$(ps -t "$tname" -o pid=,comm= 2>/dev/null \
         | awk '{n=split($2,a,"/"); if (a[n]=="claude") {print $1; exit}}')
```

The window's tty comes from AppleScript (`tty of selected tab of window id wid`),
then `ps -t` lists what is attached to it. The match is on `comm` — the executable
name — with the basename split out, and it must equal `claude` exactly. Matching
the full command line instead would produce false positives: an editor opened on
`claude-launch.command`, or any shell whose command line happens to mention
claude, would be adopted and then tiled and killed as if it were a session.

The label for each adopted window is the process's working directory:

```bash
cwd=$(lsof -a -d cwd -p "$cpid" -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)
```

**Why it sets a global instead of echoing.** `adopt_existing` appends to
`WIN_IDS[]` and `WIN_PATHS[]`. If a caller ran it as `n=$(adopt_existing)`, the
whole function would execute in a subshell and every array append would be
discarded when that subshell exited — the function would report a count while
having tracked nothing. So it sets `LAST_ADOPTED` (line 279) and callers read that
after invoking it directly. `sync_projects` uses the same side-channel pattern with
`ADDED_NAMES` / `REMOVED_NAMES`.

The same constraint shapes the parsing loops elsewhere: `while … done < "$_tmp"`
reading a temp file, never `… | while` (a pipeline puts the loop body in a subshell
too).

### Closing a window without the confirmation sheet

Terminal shows *"Do you want to terminate the running process?"* whenever a window
being closed still has a non-shell process attached. `close_window_safely`
(line 879) removes the reason for the sheet rather than trying to dismiss it:

```
tty of selected tab of window id N          (AppleScript)
  → ps -t ttysNNN -o pid=                   (every PID on that tty)
  → kill -TERM …                            (ask nicely)
  → sleep 0.2
  → kill -KILL …                            (force any stragglers)
  → poll Terminal: count of processes of selected tab, 10 × 0.15s, until 0
  → close (every window whose id is N) saving no
```

The poll matters: a fixed short wait is enough on an idle machine but not under
load, and closing before the tab has drained re-raises the very sheet the kill was
meant to avoid, leaving the window open.

**`pkill -t` is not used.** On modern macOS it silently matches nothing for the
`ttysNNN` device names — it exits cleanly, kills nothing, and gives no indication
that it did nothing. Enumerating PIDs with `ps -t` and killing them directly works.

**The launcher's own window** cannot use this path, because killing its tty would
kill the script mid-flight. `close_control_and_exit` (line 1011) schedules a
delayed closer instead — see the bug notes for why it goes through
`do shell script`.

---

## 6. Bugs found and fixed

### 6.1 Two classes of ghost window

**Symptom.** The grid slowly developed dead cells. Windows that were no longer on
screen kept being counted, so real windows got smaller and smaller, and some
layouts left visible gaps.

**Root cause.** Terminal keeps window objects in its AppleScript window list after
they stop being real windows, and there are two distinct failure shapes:

- A *tab-less husk*: `count of tabs` is 0. `exists window id X` stays true forever
  for it, Terminal's own `close` silently no-ops on it, and it cannot be fronted —
  so tiling reserved a cell that could never be filled.
- A *live tab with a dead shell*: `count of tabs > 0` but
  `count of processes of selected tab` is 0. This one is invisible to both
  `exists` and the tab count, so it accumulated in `WIN_IDS` indefinitely,
  inflated the grid, and was fronted and resized on every single tile.

**Fix.** `prune` (line 99) classifies each tracked id in one AppleScript pass and
returns a tag per window: `A` for alive, `D` for the dead-shell variant. Tab-less
husks are simply dropped from tracking, because nothing can be done with them.
Dead-shell windows are tagged for a real `close` — with no running process there is
no terminate sheet, so Terminal's `close` works on them cleanly (lines 152–166).

`retile_to_display` re-applies the same predicate before laying out the grid
(lines 660–696): a window is only healthy if `tabs > 0 && processes > 0`. The two
checks are independent on purpose — `prune` maintains the tracking arrays, the
tiling filter guards the geometry.

### 6.2 Six months of false failure logs

**Symptom.** `~/.claude-launch-debug.log` was full of "window would not close"
entries for closes that had visibly succeeded.

**Root cause.** The post-close verification was `exists window id X`. After a
*successful* close, Terminal retains a husk entry in its window list — 0 tabs,
`visible = false` — that `exists` still reports as true. Every success was being
logged as a failure, and the noise made the log useless for finding real problems.

**Fix.** A three-state classifier, `win_close_state` (line 978):

```applescript
if not (exists window id N) then return "gone"
if vis and tc > 0 then return "stuck"
return "husk"
```

- `gone` — off the list entirely.
- `husk` — still listed but invisible and/or tab-less. Harmless bookkeeping; it
  disappears when Terminal quits.
- `stuck` — still visible *with* a live tab. This is the only state that means the
  close actually failed, and the only one that escalates to the UI fallback.

### 6.3 A fallback that never once ran

**Symptom.** The System Events close fallback appeared to do nothing, in every case
where it was reached.

**Root cause.** It looked the window up by attribute `"AXWindowNumber"`. Terminal
leaves that attribute empty on every window, so the `whose` clause never matched.
Wrapped in `try`, the failure was silent — the fallback was dead code that looked
like working code.

**Fix.** Match on the window title, which is what Terminal actually exposes over
Accessibility, then raise and click the close button by subrole (lines 957–966):

```applescript
set targetWindow to (first window whose name is "$_name")
perform action "AXRaise" of targetWindow
click (first button of targetWindow whose subrole is "AXCloseButton")
```

### 6.4 The −1728 rule, applied file-wide

**Symptom.** Intermittently, nothing at all would happen: no window adopted, no
window tiled, no error printed anywhere.

**Root cause.** Iterating live window references —

```applescript
repeat with w in windows       -- don't
```

— holds an object specifier per window. If any window closes while the loop is
running, the reference dangles and AppleScript raises error −1728
(*"Can't get id of item N of every window"*). That error is not local to the
iteration: it terminates the entire script. Since all of these run under
`osascript` with output redirected, the whole operation silently produced nothing.

**Fix.** Every AppleScript block that walks windows now takes one atomic snapshot
and works with plain integers afterwards:

```applescript
set ids to {}
try
  set ids to id of every window
end try
if class of ids is not list then set ids to {ids}
repeat with i from 1 to count of ids
  set wid to item i of ids
  ...  -- look up by `window id wid`, inside its own try
end repeat
```

`id of every window` is a single evaluation, so it cannot race mid-way. Each
per-window lookup is then individually wrapped, so a window that dies between
snapshot and lookup costs one entry rather than the whole run. The rule is applied
at lines 190–196 (`open_projects`), 287–291 (`adopt_existing`), 361–363
(`find_orphan_windows`), 517–519 (`get_window_monitor`) and 1444–1456 (control
window identification). The `if class of ids is not list` guard is required
because AppleScript collapses a one-element result to a bare value.

### 6.5 "Exit doesn't close my other terminals"

**Symptom.** `exit all` left Claude-looking windows open.

**Root cause.** `exit` only ever walked `WIN_IDS`, and a window joins `WIN_IDS`
only if the launcher opened it or if `adopt_existing` found a *live* `claude`
process on its tty. That misses the most common real case: a window where claude
already quit, crashed, or was restored by macOS at login, leaving a bare `-zsh`
prompt. Terminal keeps the old title (`✳ Search levels precomputation`), so the
user still sees a Claude window — and the launcher is blind to it. Confirmed live
at the time: six such windows on screen, zero tracked.

**Fix.** `find_orphan_windows` (line 356) classifies by title instead of by
process, matching Claude Code's status glyphs plus the launcher's own:

```bash
case "$nm" in
  *✳*|*✻*|*✽*|*✢*|*✶*|*◐*|*◓*|*◑*|*◒*|*⬢*|*claude-launch.command*)
```

This is deliberately **not** a bare `*claude*` match — every shell sitting in
`~/Documents/Claude Projects` has that in its title, and sweeping those would close
unrelated terminals. Results go to `ORPHAN_IDS[]`, never `WIN_IDS[]`, so tiling
behaviour is completely unchanged; the orphan list feeds only `exit`, `exit all`
and `sweep`.

### 6.6 Fronting the wrong window

**Symptom.** An occasional out-of-place tile — one window at the right size in
completely the wrong slot, or an unrelated window suddenly resized.

**Root cause.** System Events addresses windows by z-order (`window 1` is
frontmost). The tiling code fronted the target window, waited a fixed short delay,
then acted on `window 1`. Focus changes are asynchronous, and when focus has to hop
across displays the delay was not always enough — so `window 1` was still something
else, and that something else got moved. Worse, if fronting failed entirely, the
code fell straight through and resized whatever happened to be frontmost.

**Fix.** Two independent guards (lines 815–836). A `fronted` flag, with an early
`return` if the target could not be fronted — never fall through to acting on an
unknown window. And a poll on the title (20 × 0.05 s) so the code proceeds only
once the intended window genuinely *is* `window 1`.

### 6.7 `$.NSScreen.screens.count` returns a string

**Symptom.** On a single-display machine, `tile` did nothing at all.

**Root cause.** JXA's Objective-C bridge returns `screens.count` as the string
`"1"`, not the number `1`. The single-display branch was a strict comparison:

```javascript
if (D === 1) { ... }        // "1" === 1 is false
```

so it never ran. The auto-target rule then fell through to *"filter out the main
display"*, which on a one-display machine leaves zero targets, which produces an
empty plan, which moves nothing — with no error anywhere.

**Fix.** `parseInt(screens.count, 10)` at both JXA sites that read it (lines 432
and 714).

### 6.8 Stale monitor priority → silent no-op

**Symptom.** "I opened the launcher and nothing auto-tiles."

**Root cause.** `send N` persists `N` to `~/.claude-launch-monitor-state` so future
windows land on the same monitor. A `send 3` saved with three displays attached and
replayed later on one display resolves to a display index that no longer exists.
`retile_to_display` then computes zero target displays, emits an empty plan, and
returns successfully. Every window stays where it is; nothing is logged; nothing
fails. And because the stale value is read on every subsequent open, it kept
short-circuiting forever.

**Fix.** `infer_target_monitor` (line 561) validates the saved value against the
live display count before trusting it, and deletes the state file when it is stale:

```bash
if [[ "$priority" =~ ^[0-9]+$ ]] && [[ "$priority" -le "$display_count" ]]; then
  echo "$priority"; return
fi
log_debug "infer_target_monitor: stale priority monitor '$priority' …"
rm -f "$MONITOR_STATE" 2>/dev/null
```

with the fallback being the display the control window is currently on.

### 6.9 The launcher killing itself

**Symptom.** Running a sweep occasionally killed the launcher's own session.

**Root cause.** `CONTROL_WID` was `id of front window`, captured at startup — a
guess. If anything else was frontmost at that moment (a stray Terminal window, an
app that stole focus during launch), the launcher adopted a stranger's id. Every
downstream "never touch the control window" guard then dutifully protected that
stranger, while the sweep walked over the launcher's own tty and force-killed it.

**Fix.** Pin the id to the tty this script is actually running on (lines 1443–1462):

```bash
_mytty=$(ps -p $$ -o tty= 2>/dev/null | tr -d ' ')
# then, in AppleScript, over an atomic id snapshot:
if (tty of selected tab of window id wid) is "/dev/$_mytty" then return wid as text
```

`id of front window` remains only as a last-resort fallback if the tty lookup finds
nothing.

### 6.10 "The menu stops running but the window stays open"

**Symptom.** The control window sat there with a dead prompt — visibly present, not
accepting input.

**Root cause.** Opening, closing and tiling windows hands focus around, drops
windows out of fullscreen Spaces, and resizes the launcher's own window. Any of
that can deliver a stray `SIGHUP` / `SIGTERM` / `SIGPIPE` to the launcher's shell.
With no handler, those signals terminate the process while Terminal keeps the
window on screen.

**Fix.** Trap and log them rather than dying (lines 1497–1499):

```bash
trap 'log_debug "ignored SIGHUP";  true' SIGHUP
trap 'log_debug "ignored SIGTERM"; true' SIGTERM
trap 'log_debug "ignored SIGPIPE"; true' SIGPIPE
```

Quitting is always explicit — `exit` or `exit all`.

Paired with this is transient-`read` handling in the REPL (lines 1508–1527). A
failed `read` is not necessarily EOF: a signal that interrupts the read, or a brief
tty hiccup during window juggling, lands in the same branch. So the loop checks
whether stdin is still a terminal:

```bash
if [[ -t 0 ]]; then
  eof_streak=$((eof_streak + 1))
  ...
  if (( eof_streak >= 5 )); then break; fi
  continue
fi
```

A hiccup re-prompts; only five consecutive Ctrl-Ds force an exit; a genuinely
closed stdin (not a tty) exits immediately.

### 6.11 Closing your own window without a prompt

**Symptom.** `exit all` popped the "terminate the running process?" sheet on the
launcher's own window — the one window whose whole point was to close silently.

**Root cause.** The launcher cannot kill its own tty first (that kills the script),
so it schedules a delayed closer. But a plain backgrounded child —
`(sleep 0.6; osascript …) &` — inherits the window's controlling terminal. Terminal
sees a live process on the tab and warns, on the exact window being closed.

**Fix.** Launch the closer through AppleScript's `do shell script`, which runs it
with no controlling terminal at all (lines 1011–1021):

```applescript
tell application "Terminal"
  do shell script "(sleep 0.6; osascript -e 'tell application \"Terminal\" to close (every window whose id is $CONTROL_WID) saving no') >/dev/null 2>&1 &"
end tell
```

By the time the sleep elapses, the launcher has exited, the login shell has exited,
and the close goes through silently.

### 6.12 Slow window creation lost windows permanently

**Symptom.** Occasionally — reliably when opening several projects back to back — a
window would open with no project title and never get tiled, forever.

**Root cause.** New windows are identified by diffing an id snapshot taken before
`do script` against one taken after. The "after" snapshot was a single read behind
a fixed `delay 0.5`. That is fine on an idle Terminal, but window and tab creation
lags well past 500 ms under load. When the diff came up empty, the window was never
registered: a real, visible, permanently untracked window with no custom title and
no cell in the grid.

**Fix.** Poll instead, taking a *fresh* atomic snapshot each iteration, up to ~3 s
(lines 213–238):

```applescript
set wid to missing value
repeat 30 times
  delay 0.1
  set afterIDs to {}
  try
    set afterIDs to id of every window
  end try
  if class of afterIDs is not list then set afterIDs to {afterIDs}
  repeat with anID in afterIDs
    if beforeIDs does not contain (contents of anID) then
      set wid to contents of anID
      exit repeat
    end if
  end repeat
  if wid is not missing value then exit repeat
end repeat
```

Re-snapshotting each round is what makes the poll correct rather than just longer:
the whole point is that the window list is still changing.

### 6.13 Installer: ad-hoc signing is a required step, not a nicety

**Symptom.** `Claude Launcher.app` refused to launch on Apple Silicon —
*"the application is damaged and can't be opened."*

**Root cause.** `osacompile` produces an ad-hoc-signed applet. The installer then
copies the custom icon over `Contents/Resources/applet.icns`, which changes a
sealed resource and invalidates that signature. On Apple Silicon, signature
validation is mandatory, and an *invalid* signature is worse than none — macOS
refuses to run the bundle and reports it as damaged.

**Fix.** Re-sign ad-hoc after the icon swap and verify, in
`Install Claude Launcher.command` (lines 177–196):

```bash
cp "$ICON_SRC" "$APP_DIR/Contents/Resources/applet.icns"
if codesign --force --sign - "$APP_DIR" 2>/dev/null && \
   codesign --verify "$APP_DIR" 2>/dev/null; then
```

with the recovery command printed in the warning path if it fails.

### 6.14 The config the engine ignored

**Symptom.** The installer asks two questions — where projects live, and whether to
skip Claude's per-action permission prompts — and neither answer had any effect.
`Diagnose.command` compounded it by reporting a projects folder that was not the
one the launcher used.

**Root cause.** The installer wrote both answers to
`~/.config/claude-launcher.conf` as `CLAUDE_LAUNCH_BASE` and `CLAUDE_LAUNCH_CMD`
(installer lines 105–115). The engine never sourced that file. `BASE_DIR` was a
hardcoded literal, and the per-window command was hardcoded inside the
`open_projects` AppleScript. So both installer questions were inert, and
`Diagnose.command` — which *did* read the conf — was the only component reporting
the configured value, which is why the two disagreed.

**Fix.** The engine sources the conf at startup, with a documented precedence of
environment > config > default (lines 17–35):

```bash
CONF="$HOME/.config/claude-launcher.conf"
[ -f "$CONF" ] && . "$CONF"

BASE_DIR="${CLAUDE_LAUNCH_BASE:-$HOME/Documents/Claude Projects}"
CLAUDE_CMD="${CLAUDE_LAUNCH_CMD:-claude --dangerously-skip-permissions}"
```

and the command is passed into the AppleScript as `argv[1]` rather than being
baked into the heredoc (line 187):

```bash
osascript - "$CLAUDE_CMD" "${paths[@]}" > "$_tmp" <<'OSA'
```

All three components — engine, diagnostic and installer — now read one source.

---

## 7. Targeting bash 3.2

macOS still ships `/bin/bash` 3.2.57 (2007), for licensing reasons. A `.command`
file double-clicked in Finder runs under that, not under a Homebrew bash, so the
script targets 3.2 throughout.

**No `${var,,}`.** Case-modification expansion is bash 4. Under 3.2 it is not
merely unsupported — it is a *parse* error, `bad substitution`, which aborts the
shell outright. Answering the `Open Claude in '<name>' now? [Y/n]` prompt used to
kill the entire launcher for exactly this reason. The replacements:

```bash
case "$ans" in [nN]*) return ;; esac                              # line 1234
case "$(printf '%s' "$rest" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in
  all) close_control_and_exit ;;                                  # line 1546
esac
```

**No associative arrays.** `declare -A` is bash 4. Window state that would
naturally be a map from window id to project path is instead two parallel indexed
arrays, `WIN_IDS[]` and `WIN_PATHS[]`, kept in step by index — and, correspondingly,
every place that rebuilds them rebuilds both together (`prune`, lines 168–178).
Orphan tracking uses the same pattern.

Also avoided: `mapfile` / `readarray` (bash 4), `${var^^}`, and negative array
indices. Process substitution (`< <(…)`) and `local -a` are fine — both exist in
3.2 — and are used where a pipeline would otherwise push a loop into a subshell.

---

## 8. Permission model

The launcher needs two separate macOS grants, and it probes for both at startup
rather than assuming.

### Accessibility

`check_accessibility` (line 1371) does the smallest possible real operation:

```applescript
tell application "System Events" to tell process "Terminal"
  try
    get position of window 1
    return "ok"
  on error e number n
    return "err " & n
  end try
end tell
```

Without the grant, System Events window operations fail silently — windows simply
do not move, with no error surfaced to the user. Reading a position is the same
class of operation as setting one, so if the read works the tiling will too.

The grant belongs to **Terminal**, listed under
System Settings ▸ Privacy & Security ▸ Accessibility.

### Full Disk Access

`check_full_disk_access` (line 1406) is a real probe, not a settings lookup:

```bash
if head -c 1 "/Library/Application Support/com.apple.TCC/TCC.db" >/dev/null 2>&1; then
  return
fi
```

`TCC.db` is the permissions database itself, and it is readable only by a process
that already holds Full Disk Access. If that one byte comes back, the permission is
genuinely in effect *right now* — which is stronger than anything that can be read
out of a settings plist, and immune to the common failure mode where the checkbox
is ticked but the grant has not taken effect because the app was never relaunched.

**Why the grant that matters is Terminal's.** Claude Code reads and writes across
the user's disk, but it does not hold that permission itself. It is a CLI binary,
and macOS attributes a CLI tool's file access to the application that launched it —
here, Terminal. Terminal's TCC grant is keyed to its bundle identifier,
`com.apple.Terminal`, which never changes.

That stability is the whole point. Claude Code installs each release to a new,
versioned path (`~/.local/share/claude/versions/<ver>`), so any grant ever made
against a version *path* orphans itself the next time Claude updates — the
permission is still listed in System Settings, pointing at a binary that no longer
exists there. Granting Terminal instead survives every update.

**One consequence worth knowing:** enabling Full Disk Access for Terminal makes
macOS restart Terminal. Restarting restores the previous windows — but without
their Claude sessions, since those processes are gone. The result is a screen full
of Claude-titled windows sitting at a bare `-zsh` prompt. That is exactly the
population `find_orphan_windows` classifies, and exactly what the `sweep` command
is for. The warning text at line 1414 says so.

---

## 9. Known limitations

These are current, deliberate or accepted, and documented rather than hidden.

**`open <path with spaces>` word-splits.** `do_open` is invoked unquoted
(`do_open $rest`, with an explicit `shellcheck disable=SC2086`) because it has to
accept a list of project numbers as separate arguments — `1 2 3`. A path containing
spaces therefore arrives as several tokens and fails to resolve. Project numbers and
`add "<path with spaces>"` (which passes `"$rest"` intact) both work; opening a
space-containing path directly by name does not.

**`add ~/foo` does not expand the tilde.** The path comes from `read -r`, and bash
performs tilde expansion at parse time, not on data read at runtime. `add ~/foo`
fails the `[[ -d "$path" ]]` check. Use `$HOME/foo` or an absolute path.

**Startup adopts without tiling.** Windows that already existed when the launcher
started are registered so they appear in the window list and can be closed and
managed — but they are not moved. Auto-tiling at launch would yank already-placed
windows around the instant the launcher opens. Type `tile` to fold them into the
grid.

**`send N` is sticky and not surfaced.** `send` sets a priority monitor that
persists to `~/.claude-launch-monitor-state` and applies to every future window
until changed. The menu does not display the current value, and there is no command
to clear it from inside the launcher — delete the file, or `send` somewhere else.
(A stale value is now detected and cleared automatically; see §6.8.)

**Display numbering is captured at layout time.** Geometry is read fresh on each
tile, but the launcher does not watch for display configuration changes. Plugging
in or unplugging a monitor mid-session is handled by re-running `send` or `tile`,
not automatically.

**Terminal.app only.** iTerm2, Ghostty, WezTerm and friends are not supported —
the entire automation surface is Terminal's AppleScript dictionary. This is not
checked at runtime: launched from a different terminal, the script will run and
will manipulate Terminal.app's windows rather than its own.

**One AppleScript block still interpolates a window title.** The System Events
close fallback builds `(first window whose name is "$_name")` by interpolation
(line 960). A window title containing a double quote would break that block's
quoting. It is inside a `try`, so the failure mode is the fallback not running
rather than anything worse, and it is only reached when a window is genuinely
`stuck` — but it is the one place in the file where non-integer data is not passed
through `argv`.

---

## See also

- [MULTI-MONITOR.md](MULTI-MONITOR.md) — display numbering and the `send` command
- [DEBUG-WITH-CLAUDE.md](DEBUG-WITH-CLAUDE.md) — failure modes and repairs, written to be handed to Claude Code
- `Diagnose.command` — PASS/FAIL check of every installed component
