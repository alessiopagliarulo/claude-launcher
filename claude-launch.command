#!/bin/bash
#
# claude-launch — interactive Claude launcher / window manager.
#
# Opens project folders, each in its own Terminal window running `claude`,
# and auto-tiles every window the launcher opened into a clean grid.
#
# This is a PERSISTENT control session: it keeps running until you type `exit`.
# While it runs you can open more windows, close windows, re-tile, and add or
# remove projects from the saved list — and the grid re-flows automatically.
#
# Run by double-clicking this file in Finder, or by typing:  claude-all
#
# The project list lives in:  ~/.claude-launch-projects.txt  (one path per line)
# Edit it from inside the launcher (add/del) or by hand. Folders you said no to
# in `refresh`, or removed with `del`, go in ~/.claude-launch-ignore.txt so they
# are never offered again.

CONFIG="$HOME/.claude-launch-projects.txt"
IGNORE_FILE="$HOME/.claude-launch-ignore.txt"
MONITOR_STATE="$HOME/.claude-launch-monitor-state"

# Settings written by the installer ("Install Claude Launcher.command"), which
# asks where your projects live and stores the answer as CLAUDE_LAUNCH_BASE.
# Diagnose.command reads the same file, so all three agree on one source.
CONF="$HOME/.config/claude-launcher.conf"
# shellcheck source=/dev/null
[ -f "$CONF" ] && . "$CONF"

# Base folder that holds every Claude project. New projects are created here,
# and the `base` command opens a Claude window in this folder itself.
# Precedence: environment > installer config > default.
BASE_DIR="${CLAUDE_LAUNCH_BASE:-$HOME/Documents/Claude Projects}"

# The command each project window runs. The installer asks whether to skip
# Claude's per-action permission prompts and records the answer here; set it to
# plain "claude" to keep the prompts on.
CLAUDE_CMD="${CLAUDE_LAUNCH_CMD:-claude --dangerously-skip-permissions}"

# If the launcher ever stops unexpectedly, the reason is appended here so we can
# see exactly what happened (a stray signal, a closed tty, etc.) instead of
# guessing. Harmless if it never gets written to.
DEBUG_LOG="$HOME/.claude-launch-debug.log"
log_debug() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" >> "$DEBUG_LOG"; }

# Window placement (see retile) is now fully display-aware: it reads each
# connected display's real geometry from NSScreen (which already accounts for
# the Dock, the notch/menu bar, and multi-monitor arrangement) instead of the
# old single hard-coded menu-bar margin.

# ---- Reference panel -------------------------------------------------------
# A always-on cheat sheet pinned to the LEFT edge, listing the planning skills
# and the agent tooling. Terminals tile into whatever width is left over.
#
# RESERVE_LEFT is the width in points carved out of the left of the display the
# fleet tiles onto. 0 turns the whole feature off and restores the old
# full-width behaviour. It is the first VERTICAL reservation in the launcher;
# EXT_MENUBAR and dockGap (both in retile) reserve horizontal bands the same
# way, and this deliberately mirrors their shape.
RESERVE_LEFT="${CLAUDE_LAUNCH_RESERVE_LEFT:-0}"

# The markdown the panel renders, and the title its window carries. The doc sits
# in $HOME beside the other launcher state (projects, ignore, monitor) rather
# than in the repo: this repo is public, and the reference describes a personal
# toolchain. The title must NOT contain any of the glyphs find_orphan_windows
# sweeps on (⬢ ✳ ✻ ✽ ✢ ✶ ◐ ◓ ◑ ◒), or `exit` would close the panel with the fleet.
PANEL_DOC="${CLAUDE_LAUNCH_PANEL_DOC:-$HOME/.claude-launch-reference.md}"
PANEL_TITLE="Toolkit Reference"
PANEL_WID=""

# ---- Default project list (seeded into the config on first run only) -------
DEFAULT_PROJECTS=(
  # Seeded into ~/.claude-launch-projects.txt the first time the launcher runs.
  # Leave empty to start with a blank list and add projects from the menu
  # (`add`, `new`), or pre-seed your own, e.g.:
  #   "$BASE_DIR/My Web App"
  #   "$BASE_DIR/Data Pipeline"
)

# ---- Persistent project list ----------------------------------------------
projects=()

seed_config_if_missing() {
  if [[ ! -f "$CONFIG" ]]; then
    if (( ${#DEFAULT_PROJECTS[@]} )); then
      printf '%s\n' "${DEFAULT_PROJECTS[@]}" > "$CONFIG"
    else
      : > "$CONFIG"
    fi
  fi
}

load_projects() {
  projects=()
  local line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    projects+=("$line")
  done < "$CONFIG"
}

save_projects() {
  : > "$CONFIG"
  local p
  for p in "${projects[@]}"; do
    printf '%s\n' "$p" >> "$CONFIG"
  done
}

# ---- Ignore list -----------------------------------------------------------
# Folders in BASE_DIR that should never be offered by `refresh`: ones you
# answered no to, and ones you removed with `del`. `add`/`new` take a path back
# off it. A missing file just means nothing is ignored. Reads tolerate a last
# line with no trailing newline, since the file may be edited by hand.
is_ignored() {
  [[ -n "$1" && -f "$IGNORE_FILE" ]] || return 1
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == "$1" ]] && return 0
  done < "$IGNORE_FILE"
  return 1
}

ignore_path() {
  [[ -n "$1" ]] || return 0
  is_ignored "$1" && return 0
  # Don't glue the new path onto a hand-edited last line that lacks a newline.
  if [[ -s "$IGNORE_FILE" && -n "$(tail -c 1 "$IGNORE_FILE")" ]]; then
    echo >> "$IGNORE_FILE"
  fi
  printf '%s\n' "$1" >> "$IGNORE_FILE"
}

unignore_path() {
  is_ignored "$1" || return 0
  local -a keep=()
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == "$1" ]] && continue
    keep+=("$line")
  done < "$IGNORE_FILE"
  : > "$IGNORE_FILE"
  for line in "${keep[@]}"; do
    printf '%s\n' "$line" >> "$IGNORE_FILE"
  done
}

# ---- Managed window state (parallel arrays: id <-> path) -------------------
WIN_IDS=()
WIN_PATHS=()
CONTROL_WID=""   # the launcher's own (menu) window

# When 1, the launcher's own menu window is folded into the tiling grid as its
# own cell, so it's always visible and usable instead of being buried behind the
# project windows. Set to 0 to keep it free-floating (the old behaviour).
# Toggle at runtime with the `menu` command.
TILE_CONTROL=1

# Drop any windows the user closed manually so the grid stays accurate.
prune() {
  [[ ${#WIN_IDS[@]} -eq 0 ]] && return
  local _tmp
  _tmp=$(mktemp)
  osascript - "${WIN_IDS[@]}" > "$_tmp" <<'OSA'
on run argv
  set out to {}
  tell application "Terminal"
    repeat with a in argv
      try
        -- A window whose tab died (shell exited, process killed) can persist
        -- as an empty, tab-less "ghost": `exists` alone stays true forever for
        -- it, Terminal's own `close` silently no-ops on it, and it can't be
        -- fronted for tiling. Treat 0-tab windows as dead so they get dropped
        -- from tracking instead of being retried/managed forever.
        if (exists window id (a as integer)) then
          set tc to (count of tabs of window id (a as integer))
          if tc > 0 then
            -- A SECOND, sneakier ghost variant: the tab itself still exists
            -- (tc>0) but its shell already exited normally (e.g. the process
            -- it was running finished/was killed), leaving the `processes`
            -- list empty. `exists`/tab-count alone can't tell this apart from
            -- a real, live window, so it silently accumulates in WIN_IDS
            -- forever, inflating the tiling grid and getting fronted/resized
            -- during every tile as if it were still a real project window.
            -- Unlike a 0-tab ghost, Terminal's own close works fine here (no
            -- running process means no "terminate?" confirmation sheet), so
            -- tag it for a real close instead of just dropping the tracking.
            set procCount to (count of (processes of selected tab of window id (a as integer)))
            if procCount > 0 then
              set end of out to ("A " & (a as text))
            else
              set end of out to ("D " & (a as text))
            end if
          end if
        end if
      end try
    end repeat
  end tell
  set AppleScript's text item delimiters to linefeed
  return out as text
end run
OSA
  local alive="" deadids="" _tag _wid
  while IFS=' ' read -r _tag _wid; do
    [[ -z "$_wid" ]] && continue
    if [[ "$_tag" == "A" ]]; then
      alive+="$_wid"$'\n'
    else
      deadids+="$_wid"$'\n'
    fi
  done < "$_tmp"
  rm -f "$_tmp"

  if [[ -n "$deadids" ]]; then
    local d
    while IFS= read -r d; do
      [[ -z "$d" ]] && continue
      osascript >/dev/null 2>&1 <<OSA
tell application "Terminal"
  try
    close (every window whose id is $d) saving no
  end try
end tell
OSA
      log_debug "prune: closed zombie window $d (tab alive, dead shell, 0 processes)"
    done <<< "$deadids"
  fi

  local -a NID=() NPATH=()
  local i
  for i in "${!WIN_IDS[@]}"; do
    if printf '%s\n' "$alive" | grep -qxF "${WIN_IDS[$i]}"; then
      NID+=("${WIN_IDS[$i]}")
      NPATH+=("${WIN_PATHS[$i]}")
    fi
  done
  WIN_IDS=("${NID[@]}")
  WIN_PATHS=("${NPATH[@]}")
}

# Open one Claude window per path; capture each new window id (order-matched).
open_projects() {
  local -a paths=("$@")
  [[ ${#paths[@]} -eq 0 ]] && return
  local ids _tmp
  _tmp=$(mktemp)
  # argv[1] is the command to run in each window; the rest are project paths.
  osascript - "$CLAUDE_CMD" "${paths[@]}" > "$_tmp" <<'OSA'
on run argv
  set out to {}
  set claudeCmd to item 1 of argv
  tell application "Terminal"
    activate
    repeat with p in (items 2 thru -1 of argv)
      -- Snapshot existing window IDs before opening. This must be ONE atomic
      -- `id of every window` call, not a per-window loop: looping over live
      -- window references races against windows closing mid-loop and throws
      -- "Can't get id of item N of every window" (-1728), killing the whole
      -- script so the new window is never registered.
      set beforeIDs to {}
      try
        set beforeIDs to id of every window
      end try
      if class of beforeIDs is not list then set beforeIDs to {beforeIDs}

      -- Friendly project name (the folder's basename) for the window title, so
      -- you can always tell at a glance which window is which project.
      set projName to do shell script "basename " & quoted form of (p as text)

      set cmd to "cd " & quoted form of (p as text) & " && " & claudeCmd
      do script cmd

      -- Find the new window by comparing with the snapshot. Same rule: take
      -- one atomic ID snapshot and diff plain integers — never dereference
      -- live window objects in a loop.
      --
      -- Poll for it instead of a single fixed delay: a one-shot 0.5s wait is
      -- fine when Terminal is idle, but under load (many windows opening back
      -- to back, as regularly happens here) window/tab creation can lag past
      -- that, and the new window is then never found — a real, visible,
      -- permanently untracked "ghost" window that never gets a title or gets
      -- tiled. Poll in short steps, up to ~3s total, taking a fresh atomic
      -- snapshot each time.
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
      if wid is not missing value then
        set end of out to (wid as text)
        -- Pin the project name into the window's title bar. Terminal keeps this
        -- fixed title even after Claude's full-screen UI takes over the window.
        try
          set custom title of selected tab of window id wid to ("⬢ " & projName)
        end try
      end if
    end repeat
  end tell
  set AppleScript's text item delimiters to linefeed
  return out as text
end run
OSA
  ids=$(< "$_tmp"); rm -f "$_tmp"
  local idx=0 line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    WIN_IDS+=("$line")
    WIN_PATHS+=("${paths[$idx]}")
    idx=$((idx+1))
  done <<< "$ids"
}

# Detect Terminal windows that are ALREADY running `claude` but the launcher
# didn't open (e.g. ones you started by hand before launching this), and adopt
# them into the managed list so they show up in the window list and can be
# tiled / closed like the rest.
#
# Detection is by the window's foreground process, not its title: we read each
# window's tty and look for a process whose executable basename is exactly
# `claude`. Matching the executable name (ps -o comm=) rather than the full
# command line avoids false positives such as an editor opened on a file named
# "claude-launch.command". The launcher's own window (running this bash script)
# and any window we already track are skipped.
#
# Sets LAST_ADOPTED to the number of windows newly adopted. It must NOT echo its
# result for a caller to capture via $(...) — command substitution runs in a
# subshell, so the appends to WIN_IDS/WIN_PATHS would be made in that subshell
# and lost. Callers invoke it directly and then read LAST_ADOPTED.
LAST_ADOPTED=0
adopt_existing() {
  # One AppleScript pass: every current window id paired with its tty.
  local _tmp
  _tmp=$(mktemp)
  osascript > "$_tmp" <<'OSA'
on run
  set out to {}
  tell application "Terminal"
    -- Atomic id snapshot, then look each window up BY ID. Never iterate live
    -- window references (`repeat with w in windows`): if any window closes
    -- mid-loop the reference dangles, AppleScript throws -1728 and the whole
    -- script dies, so nothing gets adopted at all. This is the file's own
    -- documented rule -- adopt_existing was the last place still breaking it.
    set ids to {}
    try
      set ids to id of every window
    end try
    if class of ids is not list then set ids to {ids}
    repeat with i from 1 to count of ids
      set wid to item i of ids
      set tt to ""
      try
        set tt to tty of selected tab of window id wid
      end try
      set end of out to ((wid as text) & " " & tt)
    end repeat
  end tell
  set AppleScript's text item delimiters to linefeed
  return out as text
end run
OSA
  local adopted=0 wid tt tname cpid cwd x known
  while IFS=' ' read -r wid tt; do
    [[ -z "$wid" ]] && continue
    [[ "$wid" == "$CONTROL_WID" ]] && continue        # never adopt ourselves
    known=0
    for x in "${WIN_IDS[@]}"; do
      [[ "$x" == "$wid" ]] && { known=1; break; }
    done
    [[ $known -eq 1 ]] && continue                     # already tracked
    [[ -z "$tt" ]] && continue
    tname="${tt##*/}"
    # Is a `claude` process running on this window's tty? (basename match)
    cpid=$(ps -t "$tname" -o pid=,comm= 2>/dev/null \
             | awk '{n=split($2,a,"/"); if (a[n]=="claude") {print $1; exit}}')
    [[ -z "$cpid" ]] && continue
    # Best-effort label: the claude process's working dir = the project folder.
    cwd=$(lsof -a -d cwd -p "$cpid" -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)
    [[ -z "$cwd" ]] && cwd="(adopted window $wid)"
    WIN_IDS+=("$wid")
    WIN_PATHS+=("$cwd")
    adopted=$((adopted+1))
  done < "$_tmp"
  rm -f "$_tmp"
  LAST_ADOPTED=$adopted
}

# ---- Orphan (dead-claude) window sweep --------------------------------------
# BUG FIXED 2026-08-25: `exit` / `exit all` only ever closed windows listed in
# WIN_IDS, and a window only gets into WIN_IDS if the launcher opened it, or if
# adopt_existing found a LIVE process whose comm basename is exactly `claude` on
# its tty. That misses the most common real case: a Terminal window where claude
# has already exited (quit, crashed, or the window was restored by macOS at
# login) and left a bare `-zsh` prompt behind. Terminal keeps the old Claude Code
# title (e.g. "✳ Search levels precomputation"), so the user still sees a
# Claude window on screen -- but the launcher is completely blind to it and
# `exit all` walks right past it. That is the reported "exit doesn't close my
# other terminals" symptom (confirmed live: 6 such windows, 0 tracked).
#
# So classify by TITLE as well as by process: any window whose title carries a
# Claude Code status glyph, or mentions claude / the launcher, counts as part of
# the fleet even with nothing running in it. Results go into ORPHAN_IDS, NOT
# WIN_IDS, so tiling behaviour is unchanged -- this only feeds `exit`,
# `exit all` and the `sweep` command.
ORPHAN_IDS=()
ORPHAN_NAMES=()
find_orphan_windows() {
  ORPHAN_IDS=()
  ORPHAN_NAMES=()
  local _tmp
  _tmp=$(mktemp)
  # Atomic id snapshot + per-id lookup (never iterate live window refs -- a
  # window closing mid-loop dangles the reference and kills the whole script
  # with -1728).
  osascript > "$_tmp" 2>/dev/null <<'OSA'
on run
  set out to ""
  tell application "Terminal"
    set ids to id of every window
    if class of ids is not list then set ids to {ids}
    repeat with i from 1 to count of ids
      set wid to item i of ids
      set nm to ""
      try
        set nm to name of window id wid
      end try
      set out to out & wid & " " & nm & linefeed
    end repeat
  end tell
  return out
end run
OSA
  local wid nm x known
  while IFS=' ' read -r wid nm; do
    [[ -z "$wid" ]] && continue
    [[ "$wid" == "$CONTROL_WID" ]] && continue     # never sweep ourselves
    known=0
    for x in "${WIN_IDS[@]}"; do
      [[ "$x" == "$wid" ]] && { known=1; break; }
    done
    [[ $known -eq 1 ]] && continue                 # already handled via WIN_IDS
    case "$nm" in
      # Claude Code status glyphs + the launcher's own ⬢ title, plus a dead
      # second launcher window. Deliberately NOT a bare *claude* match: every
      # shell sitting in ~/Documents/Claude Projects would match that.
      *✳*|*✻*|*✽*|*✢*|*✶*|*◐*|*◓*|*◑*|*◒*|*⬢*|*claude-launch.command*)
        ORPHAN_IDS+=("$wid")
        ORPHAN_NAMES+=("$nm")
        ;;
    esac
  done < "$_tmp"
  rm -f "$_tmp"
}

# Close every fleet window the launcher knows about: the tracked ones (WIN_IDS,
# refreshed via prune + adopt_existing) plus any orphaned dead-claude windows.
close_all_fleet_windows() {
  local _wid i
  prune
  adopt_existing            # fold in live claude windows we aren't tracking yet
  for _wid in "${WIN_IDS[@]}"; do
    close_window_safely "$_wid"
  done
  find_orphan_windows
  if [[ ${#ORPHAN_IDS[@]} -gt 0 ]]; then
    echo "  also closing ${#ORPHAN_IDS[@]} window(s) with no live claude process:"
    for i in "${!ORPHAN_IDS[@]}"; do
      echo "      - ${ORPHAN_NAMES[$i]}"
      close_window_safely "${ORPHAN_IDS[$i]}"
    done
  fi
  prune
}

# Helper to compute display parameters for the JavaScript tiling engine.
# Returns display info including which ones are "main" and their positions.
# Any arguments are passed straight through to the JXA script (none today).
# shellcheck disable=SC2120
get_display_info() {
  osascript -l JavaScript - "$@" <<'JXA'
function run(argv) {
  ObjC.import('AppKit');
  var screens = $.NSScreen.screens, D = parseInt(screens.count, 10);
  var H0 = screens.objectAtIndex(0).frame.size.height;

  var displays = [];
  for (var i = 0; i < D; i++) {
    var s = screens.objectAtIndex(i), fr = s.frame, v = s.visibleFrame;
    var isMain = (fr.origin.x === 0 && fr.origin.y === 0);
    var fT = H0 - (fr.origin.y + fr.size.height);
    var vL = v.origin.x, vR = v.origin.x + v.size.width;
    var vT = H0 - (v.origin.y + v.size.height);
    var vB = H0 - v.origin.y;
    var T = isMain ? vT : Math.max(vT, fT + 25);
    displays.push({
      index: i,
      isMain: isMain,
      posX: fr.origin.x,
      L: Math.round(vL),
      R: Math.round(vR),
      T: Math.round(T),
      B: Math.round(vB),
      width: Math.round(vR - vL),
      height: Math.round(vB - T)
    });
  }
  displays.sort(function(a, b){ return a.posX - b.posX; });
  return JSON.stringify(displays);
}
JXA
}

# Get all display information once and cache it
get_displays_array() {
  local info
  info="$(get_display_info)"
  echo "$info"
}

# Find display by identifier: "main" (primary), "1" (leftmost), "2" (second from left), etc.
find_target_display() {
  local target="$1"
  local displays_json="$2"

  osascript -l JavaScript - "$displays_json" "$target" <<'JXA'
function run(argv) {
  var displays = JSON.parse(argv[0]);
  var target = argv[1];

  if (target === "main") {
    for (var i = 0; i < displays.length; i++) {
      if (displays[i].isMain) return displays[i].index;
    }
    return displays[0].index;
  }

  var idx = parseInt(target, 10) - 1;
  if (idx >= 0 && idx < displays.length) {
    return displays[idx].index;
  }
  return null;
}
JXA
}

# Get the priority monitor (which was last targeted by `send`).
# Returns the monitor identifier (main, 1, 2, etc.) or empty string if none set.
get_priority_monitor() {
  if [[ -f "$MONITOR_STATE" ]]; then
    cat "$MONITOR_STATE"
  fi
}

# Set the priority monitor after a `send` command.
# This is the monitor where new windows will be auto-tiled until another `send` changes it.
set_priority_monitor() {
  local target="$1"
  printf '%s\n' "$target" > "$MONITOR_STATE"
}

# Determine which monitor a specific Terminal window is on.
# Returns the monitor name ("main", "1", "2", etc.) or empty if unable to determine.
get_window_monitor() {
  local wid="$1"
  local displays_json="$2"

  # Get the position of the specified window using its ID
  local pos
  # Direct `window id` lookup — never loop over live window references (a
  # window closing mid-loop throws -1728 and the lookup silently fails).
  pos=$(osascript 2>/dev/null <<OSA
tell application "Terminal"
  try
    return position of window id $wid
  end try
end tell
OSA
)

  if [[ -z "$pos" ]]; then
    return
  fi

  # Parse position as "{x, y}"
  local x="${pos#*{}"
  x="${x%,*}"
  local y="${pos##*, }"
  y="${y%%[!0-9-]*}"

  # Find which display this position falls into
  osascript -l JavaScript - "$displays_json" "$x" "$y" <<'JXA'
function run(argv) {
  var displays = JSON.parse(argv[0]);
  var x = parseInt(argv[1]);
  var y = parseInt(argv[2]);

  for (var i = 0; i < displays.length; i++) {
    var d = displays[i];
    if (x >= d.L && x < d.R) {
      if (d.isMain) return "main";
      return String(i + 1);
    }
  }
  return "";
}
JXA
}

# Infer the target monitor for new windows based on:
#   1. If priority monitor is set, use that
#   2. Otherwise, use the monitor where the base terminal (launcher) is
infer_target_monitor() {
  local displays_json="$1"

  local display_count
  display_count=$(grep -o '"index":' <<< "$displays_json" | wc -l | tr -d ' ')

  # Check if a priority monitor is set (from a prior `send` command)
  local priority
  priority=$(get_priority_monitor)
  if [[ -n "$priority" ]]; then
    if [[ "$priority" == "main" ]]; then
      echo "$priority"
      return
    fi
    if [[ "$priority" =~ ^[0-9]+$ ]] && [[ "$priority" -le "$display_count" ]]; then
      echo "$priority"
      return
    fi
    # Stale priority (e.g. saved by a `send N` while N displays were
    # connected, but fewer are connected now) — trusting it blindly makes
    # retile_to_display target a display index that no longer exists, which
    # silently computes zero target displays and returns an empty layout
    # plan: every window stays wherever it was, with no error anywhere.
    # That's the "opened the launcher, nothing auto-tiles" symptom. Clear it
    # so it doesn't keep short-circuiting every future open/tile.
    log_debug "infer_target_monitor: stale priority monitor '$priority' (only $display_count display(s) now) — clearing and falling back"
    rm -f "$MONITOR_STATE" 2>/dev/null
  fi

  # No priority set; default to the base terminal's monitor
  if [[ -z "$CONTROL_WID" ]]; then
    echo ""
    return
  fi

  # Get the base terminal's monitor
  local base_monitor
  base_monitor=$(get_window_monitor "$CONTROL_WID" "$displays_json")
  if [[ -n "$base_monitor" ]]; then
    echo "$base_monitor"
  fi
}

# Re-flow every managed window across the right display(s) into a near-square
# grid, with each window filling its cell. Display logic:
#   * Only one display connected -> tile across that (main) screen.
#   * More than one display       -> tile across the NON-main (external)
#                                     screens only, leaving the laptop free.
# Geometry comes from NSScreen (accurate Dock / notch / multi-monitor layout).
#
# Two macOS gotchas this handles, both of which made the old launcher misbehave:
#   1. A Terminal window in native macOS fullscreen ("takes over the screen")
#      lives in its own Space and cannot be moved or resized — so we first drop
#      it out of fullscreen via the Accessibility API.
#   2. Terminal's own `set bounds` refuses to move a window to another display
#      (it clamps the rect to the current screen) and reports points in a way
#      that breaks across Retina + non-Retina monitors. The Accessibility
#      `position`/`size` attributes move cleanly across displays, so we use
#      those to place each window.
# ---- Reference panel --------------------------------------------------------
# A Terminal window pinned to the reserved left strip, rendering TOOLKIT-
# REFERENCE.md through glow's own pager. It is deliberately a Terminal window
# and not a browser: every placement path in this script is
# `tell process "Terminal"`, so this reuses the existing positioning code
# verbatim instead of growing a second one.
#
# It is tracked in PANEL_WID only, never in WIN_IDS, so it is not a project
# window: `prune`, `close`, `exit` and the orphan sweep all leave it alone. Two
# existing gates already exclude it for free — adopt_existing only adopts ttys
# running a process named exactly `claude`, and find_orphan_windows matches on
# the title glyphs that PANEL_TITLE avoids.

panel_is_alive() {
  [[ -n "$PANEL_WID" ]] || return 1
  osascript - "$PANEL_WID" <<'OSA' 2>/dev/null | grep -q '^yes$'
on run argv
  set theID to (item 1 of argv) as integer
  tell application "Terminal"
    try
      if (count of tabs of window id theID) > 0 then return "yes"
    end try
  end tell
  return "no"
end run
OSA
}

open_panel() {
  (( RESERVE_LEFT > 0 )) || return 0
  panel_is_alive && return 0

  if [[ ! -f "$PANEL_DOC" ]]; then
    printf '  Reference panel: no doc at %s — skipping.\n' "$PANEL_DOC"
    return 0
  fi

  # glow renders the markdown; without it fall back to less so the panel still
  # works on a machine that never installed it.
  local viewer
  if command -v glow >/dev/null 2>&1; then
    viewer="glow -p -w 44 $(printf '%q' "$PANEL_DOC")"
  else
    viewer="less -R $(printf '%q' "$PANEL_DOC")"
  fi

  # Same id-diffing trick open_projects uses: snapshot ids, open, then take the
  # one that appeared. Reading "front window" here would race with Terminal.
  local before after
  before=$(osascript -e 'tell application "Terminal" to get id of every window' 2>/dev/null)
  osascript - "$viewer" "$PANEL_TITLE" <<'OSA' >/dev/null 2>&1
on run argv
  set theCmd to item 1 of argv
  set theTitle to item 2 of argv
  tell application "Terminal"
    do script theCmd
    delay 0.3
    try
      set custom title of selected tab of front window to theTitle
    end try
  end tell
end run
OSA

  local tries=0
  while (( tries < 30 )); do
    after=$(osascript -e 'tell application "Terminal" to get id of every window' 2>/dev/null)
    PANEL_WID=$(printf '%s\n' "$after" | tr ',' '\n' | tr -d ' ' | grep -vxF -f <(printf '%s\n' "$before" | tr ',' '\n' | tr -d ' ') | head -1)
    [[ -n "$PANEL_WID" ]] && break
    sleep 0.1
    tries=$((tries + 1))
  done

  if [[ -z "$PANEL_WID" ]]; then
    log_debug "open_panel: could not identify the panel window"
    printf '  Reference panel: opened but could not be tracked (it will not auto-place).\n'
    return 0
  fi
  log_debug "open_panel: panel window id=$PANEL_WID"
  return 0
}

close_panel() {
  panel_is_alive || { PANEL_WID=""; return 0; }
  osascript - "$PANEL_WID" <<'OSA' >/dev/null 2>&1
on run argv
  set theID to (item 1 of argv) as integer
  tell application "Terminal"
    try
      close window id theID
    end try
  end tell
end run
OSA
  PANEL_WID=""
}

retile() {
  retile_to_display ""
}

# Tile windows to a specific display. If target_display is empty, use auto logic.
# target_display can be "main", "1" (leftmost), "2" (second), etc.
retile_to_display() {
  local target_display="$1"
  prune
  # Fold in any claude window that isn't tracked yet before laying out the grid:
  # one you opened by hand, one whose id-capture raced during open_projects, or
  # one left over from a previous launcher instance. WITHOUT this, only windows
  # the launcher itself opened ever get tiled, so a "new project" window that
  # slipped tracking just floats at its default size, untiled — the exact
  # "not auto-tiling when I open new projects" symptom. Startup deliberately
  # adopts WITHOUT tiling (see the boot section near the bottom of this file) so
  # it doesn't yank already-placed windows around the instant you launch; but any
  # time we're actively tiling (a manual `tile`, or the auto-retile after `open`)
  # we want every live claude window pulled into the grid. adopt_existing skips
  # the launcher's own control window and anything already tracked, so this is a
  # cheap no-op when there's nothing new.
  adopt_existing
  [[ ${#WIN_IDS[@]} -eq 0 ]] && return

  # Windows to place: every managed project window, plus (when TILE_CONTROL=1)
  # the launcher's own menu window so it takes a grid cell of its own instead of
  # sitting behind the others. Guard against double-adding it in case it ever got
  # adopted into WIN_IDS.
  local -a TILE_IDS=("${WIN_IDS[@]}")
  if [[ "$TILE_CONTROL" == "1" && -n "$CONTROL_WID" ]]; then
    local _x _have=0
    for _x in "${WIN_IDS[@]}"; do
      [[ "$_x" == "$CONTROL_WID" ]] && { _have=1; break; }
    done
    [[ $_have -eq 0 ]] && TILE_IDS+=("$CONTROL_WID")
  fi

  # Drop broken (0-tab) "ghost" windows before computing the grid. Such a
  # window can't be closed or fronted (see prune/close_window_safely), so
  # including it in the grid math would reserve a cell that can never be
  # filled, leaving a dead gap in the layout.
  local _tabcounts
  _tabcounts=$(osascript - "${TILE_IDS[@]}" <<'OSA'
on run argv
  set out to ""
  tell application "Terminal"
    repeat with a in argv
      set tc to 0
      set pc to 0
      try
        set tc to count of tabs of window id (a as integer)
      end try
      if tc > 0 then
        try
          set pc to count of (processes of selected tab of window id (a as integer))
        end try
      end if
      set out to out & a & " " & tc & " " & pc & linefeed
    end repeat
  end tell
  return out
end run
OSA
)
  local -a HEALTHY=()
  local _id _tc _pc
  while IFS=' ' read -r _id _tc _pc; do
    [[ -z "$_id" ]] && continue
    if [[ "$_tc" -gt 0 && "$_pc" -gt 0 ]]; then
      HEALTHY+=("$_id")
    elif [[ "$_tc" -gt 0 ]]; then
      log_debug "retile: skipping zombie (dead shell, 0 processes) window $_id"
    else
      log_debug "retile: skipping broken (0-tab) window $_id"
    fi
  done <<< "$_tabcounts"
  TILE_IDS=("${HEALTHY[@]}")
  [[ ${#TILE_IDS[@]} -eq 0 ]] && return

  # 1) Build a placement plan from real per-display geometry.
  #    Emits one "winID L T W H" line per window (top-left points).
  local _plan
  _plan=$(mktemp)
  osascript -l JavaScript - "${TILE_IDS[@]}" "$target_display" "$RESERVE_LEFT" > "$_plan" <<'JXA'
function run(argv) {
  ObjC.import('AppKit');
  var ids = [], target = "";
  // The last TWO argv entries are the target display and the left reservation,
  // so the id scan stops short of both. A numeric target like "1" would
  // otherwise parseInt straight into the window-id list.
  for (var i = 0; i < argv.length - 2; i++) {
    var v = parseInt(argv[i], 10);
    if (!isNaN(v)) ids.push(v);
  }
  target = argv[argv.length - 2];
  var reserveLeft = parseInt(argv[argv.length - 1], 10) || 0;
  var n = ids.length; if (n === 0) return "";

  var screens = $.NSScreen.screens, D = parseInt(screens.count, 10);
  var H0 = screens.objectAtIndex(0).frame.size.height;
  var EXT_MENUBAR = 25;

  // The Dock only carves space out of visibleFrame on the display it is
  // CURRENTLY on — but it follows the cursor across displays, so tiles laid
  // to another display's full height end up behind it later. Measure the
  // Dock's bottom strip (largest frame-vs-visible bottom gap across all
  // displays) and reserve it on EVERY display.
  var dockGap = 0;
  for (var i = 0; i < D; i++) {
    var s0 = screens.objectAtIndex(i);
    var g = s0.visibleFrame.origin.y - s0.frame.origin.y;
    if (g > dockGap) dockGap = g;
  }

  var displays = [];
  for (var i = 0; i < D; i++) {
    var s = screens.objectAtIndex(i), fr = s.frame, v = s.visibleFrame;
    var isMain = (fr.origin.x === 0 && fr.origin.y === 0);
    var fT = H0 - (fr.origin.y + fr.size.height);
    var vL = v.origin.x, vR = v.origin.x + v.size.width;
    var vT = H0 - (v.origin.y + v.size.height);
    var vB = H0 - Math.max(v.origin.y, fr.origin.y + dockGap);
    var T = isMain ? vT : Math.max(vT, fT + EXT_MENUBAR);
    displays.push({ index: i, isMain: isMain, posX: fr.origin.x,
                    L: Math.round(vL), R: Math.round(vR),
                    T: Math.round(T),  B: Math.round(vB) });
  }
  displays.sort(function(a, b){ return a.posX - b.posX; });

  var targets = [];
  if (target && target !== "") {
    if (target === "main") {
      for (var j = 0; j < displays.length; j++) {
        if (displays[j].isMain) { targets.push(displays[j]); break; }
      }
      if (targets.length === 0) targets = [displays[0]];
    } else {
      var idx = parseInt(target, 10) - 1;
      if (idx >= 0 && idx < displays.length) {
        targets.push(displays[idx]);
      }
    }
  } else {
    targets = (D === 1) ? displays
                        : displays.filter(function(d){ return !d.isMain; });
  }

  if (targets.length === 0) return "";
  var T2 = targets.length, base = Math.floor(n / T2), rem = n % T2;
  var counts = targets.map(function(_, i){ return base + (i < rem ? 1 : 0); });

  var lines = [], idx = 0;

  // The reference panel owns a strip down the left of the FIRST target display
  // (leftmost, since targets are sorted by posX). Gating on the first target
  // rather than on isMain matters: with an external attached, a bare `tile`
  // deliberately skips the main display, so an isMain gate would leave the
  // reservation somewhere the fleet never tiles. Emitting the panel's own rect
  // from the same numbers the grid uses is what keeps the strip and the panel
  // from drifting apart — one calculation, not two.
  if (reserveLeft > 0) {
    var p = targets[0];
    lines.push("PANEL " + Math.round(p.L) + " " + Math.round(p.T) + " " +
               Math.round(reserveLeft) + " " + Math.round(p.B - p.T));
  }

  for (var t = 0; t < T2; t++) {
    var k = counts[t]; if (k === 0) continue;
    var d = targets[t];
    // Only the first target gives up space; the rest tile edge to edge.
    var dL = (t === 0 && reserveLeft > 0) ? d.L + reserveLeft : d.L;
    var dw = d.R - dL, dh = d.B - d.T;
    var cols = Math.ceil(Math.sqrt(k)), rows = Math.ceil(k / cols);
    var cellH = dh / rows;
    for (var row = 0; row < rows; row++) {
      var inRow = Math.min(cols, k - row * cols), cellW = dw / inRow;
      for (var c = 0; c < inRow; c++) {
        lines.push(ids[idx++] + " " +
                   Math.round(dL + c * cellW) + " " +
                   Math.round(d.T + row * cellH) + " " +
                   Math.round(cellW) + " " + Math.round(cellH));
      }
    }
  }
  return lines.join("\n");
}
JXA

  # 2) Apply each window's slot: front it, drop fullscreen, then position+size.
  local id L T W H
  while read -r id L T W H; do
    [[ -z "$id" ]] && continue
    # The plan's "PANEL" line carries the reserved strip's rect rather than a
    # window id, because the JXA that lays out the grid is also what decides how
    # wide the strip is. Swap in the live panel window; if the panel isn't open
    # the strip is simply left empty rather than handing "PANEL" to AppleScript,
    # which would fail its `as integer` coercion.
    if [[ "$id" == "PANEL" ]]; then
      if [[ -n "$PANEL_WID" ]] && panel_is_alive; then
        id="$PANEL_WID"
      else
        continue
      fi
    fi
    osascript - "$id" "$L" "$T" "$W" "$H" <<'OSA'
on run argv
  set theID to (item 1 of argv) as integer
  set L to (item 2 of argv) as integer
  set T to (item 3 of argv) as integer
  set W to (item 4 of argv) as integer
  set H to (item 5 of argv) as integer

  -- Belt-and-suspenders: retile_to_display already filters out 0-tab windows,
  -- but re-check here too in case one died in the gap between that filter and
  -- this placement step.
  tell application "Terminal"
    set tabCount to 0
    try
      set tabCount to count of tabs of window id theID
    end try
  end tell
  if tabCount is 0 then return

  set fronted to false
  set wname to ""
  try
    tell application "Terminal"
      set frontmost of window id theID to true
      set wname to name of window id theID
      set fronted to true
    end tell
  end try
  -- If we couldn't front the intended window, bail instead of falling through
  -- to blindly resize whatever "window 1" currently is — that used to be able
  -- to clobber an unrelated window's position (the "occasional out-of-place
  -- tile").
  if not fronted then return
  tell application "System Events" to tell process "Terminal"
    -- Wait until the window we fronted really IS window 1. A fixed short
    -- delay isn't enough when focus hops across displays, and acting on
    -- "window 1" too early moves the WRONG window (the occasional
    -- out-of-place tile).
    if wname is not "" then
      repeat 20 times
        try
          if (title of window 1) is wname then exit repeat
        end try
        delay 0.05
      end repeat
    else
      delay 0.15
    end if
    try
      if (value of attribute "AXFullScreen" of window 1) is true then
        set value of attribute "AXFullScreen" of window 1 to false
        delay 1.0
      end if
    end try
    try
      set position of window 1 to {L, T}
      set size of window 1 to {W, H}
      delay 0.1
      set position of window 1 to {L, T}   -- re-pin after size snap
      set size of window 1 to {W, H}       -- re-apply: the first size can get clamped by the OLD display when crossing screens
    end try
  end tell
end run
OSA
  done < "$_plan"
  rm -f "$_plan"
}

# Bring the launcher's own window back to the front after juggling windows.
focus_control() {
  [[ -z "$CONTROL_WID" ]] && return
  osascript >/dev/null 2>&1 <<OSA
tell application "Terminal"
  try
    set frontmost of window id $CONTROL_WID to true
  end try
end tell
OSA
}

# Close a managed Claude window WITHOUT macOS's "terminate the running process?"
# prompt. Terminal only warns when a window still has a live non-shell process,
# so we first kill everything attached to that window's tty (claude/node/mcp +
# the shell). Once nothing is running, the close goes through silently.
#
# NOTE: `pkill -t` is unreliable on macOS (it silently matches nothing for the
# modern ttysNNN device names). So instead we enumerate the PIDs on the window's
# tty with `ps -t`, which works, and kill those PIDs directly.
close_window_safely() {
  local wid="$1"
  local tty
  tty=$(osascript 2>/dev/null <<OSA
tell application "Terminal"
  try
    return tty of selected tab of window id $wid
  end try
end tell
OSA
)
  if [[ -n "$tty" ]]; then
    local tname="${tty##*/}"             # e.g. ttys004
    local -a pids=()
    local p
    while IFS= read -r p; do
      [[ -n "$p" ]] && pids+=("$p")
    done < <(ps -t "$tname" -o pid= 2>/dev/null)
    if [[ ${#pids[@]} -gt 0 ]]; then
      kill -TERM "${pids[@]}" 2>/dev/null   # ask nicely first
      /bin/sleep 0.2
      kill -KILL "${pids[@]}" 2>/dev/null   # force-kill any stragglers
      # Wait until Terminal itself reports the tab has drained. A fixed 0.1s
      # isn't enough under load, and closing early re-raises the "terminate
      # running processes?" sheet, which leaves the window open.
      local _n _pc
      for _n in 1 2 3 4 5 6 7 8 9 10; do
        _pc=$(osascript 2>/dev/null <<OSA
tell application "Terminal"
  try
    return (count of (processes of selected tab of window id $wid)) as text
  end try
  return "0"
end tell
OSA
)
        [[ "$_pc" == "0" ]] && break
        /bin/sleep 0.15
      done
    fi
  else
    log_debug "close_window_safely: no tty for window $wid - closing without killing first"
  fi
  osascript >/dev/null 2>&1 <<OSA
tell application "Terminal"
  try
    close (every window whose id is $wid) saving no
  end try
end tell
OSA

  # Verify the close actually took effect.
  #
  # FIXED 2026-08-25: the old check was just `exists window id X`, which is far
  # too strict. After its tab dies, Terminal keeps a husk entry in its
  # AppleScript window list -- 0 tabs, visible = false -- that `exists` still
  # reports as true even though the window is GONE from the user's screen. So
  # every successful close was being logged as "would not close (likely a 0-tab
  # ghost)", which is what filled the debug log with false failures for months.
  # A window only counts as genuinely stuck if it is still VISIBLE.
  #
  # Also fixed: the System Events fallback matched on attribute
  # "AXWindowNumber", which Terminal leaves EMPTY on every window -- so the
  # lookup never matched and the fallback never actually ran. Match on the
  # window's title instead, which is what AX actually exposes.
  local _state _name
  _state=$(win_close_state "$wid")
  if [[ "$_state" == "stuck" ]]; then
    _name=$(osascript 2>/dev/null <<OSA
tell application "Terminal"
  try
    return name of window id $wid
  end try
  return ""
end tell
OSA
)
    if [[ -n "$_name" ]]; then
      osascript >/dev/null 2>&1 <<OSA
tell application "System Events" to tell process "Terminal"
  try
    set targetWindow to (first window whose name is "$_name")
    perform action "AXRaise" of targetWindow
    click (first button of targetWindow whose subrole is "AXCloseButton")
  end try
end tell
OSA
      /bin/sleep 0.3
    fi
    _state=$(win_close_state "$wid")
    [[ "$_state" == "stuck" ]] && log_debug "close_window_safely: window $wid ($_name) is still visible after close + UI fallback; leaving it as-is"
  fi
}

# Classify a window id after a close attempt:
#   gone   - not in Terminal's window list at all
#   husk   - still listed but invisible and/or tab-less: off the user's screen,
#            harmless bookkeeping that disappears when Terminal quits
#   stuck  - still visible with a live tab, i.e. the close really did fail
win_close_state() {
  osascript 2>/dev/null <<OSA
tell application "Terminal"
  try
    if not (exists window id $1) then return "gone"
  on error
    return "gone"
  end try
  set vis to false
  set tc to 0
  try
    set vis to visible of window id $1
  end try
  try
    set tc to count of tabs of window id $1
  end try
  if vis and tc > 0 then return "stuck"
  return "husk"
end tell
OSA
}

# Close the launcher's OWN window and exit, also without a prompt. We can't kill
# our own tty (that would kill this script first), so instead we schedule the
# close to run shortly after this script exits — by then the launcher process is
# gone and the window's only (login) shell has exited, so Terminal won't warn.
#
# The closer MUST NOT be a plain background child of this window: such a child
# inherits this window's controlling tty, so Terminal would see it as a "running
# process" and pop the terminate-processes prompt on the very window we're
# closing. We launch it via AppleScript's `do shell script` instead, which runs
# the helper with NO controlling terminal — fully detached from this window — so
# the close goes through silently.
close_control_and_exit() {
  if [[ -n "$CONTROL_WID" ]]; then
    osascript >/dev/null 2>&1 <<OSA
tell application "Terminal"
  do shell script "(sleep 0.6; osascript -e 'tell application \"Terminal\" to close (every window whose id is $CONTROL_WID) saving no') >/dev/null 2>&1 &"
end tell
OSA
  fi
  exit 0
}

# ---- Display ---------------------------------------------------------------
show_projects() {
  echo
  echo "Projects (saved list):"
  local i
  for i in "${!projects[@]}"; do
    printf "  %2d) %s\n" "$((i+1))" "$(basename "${projects[$i]}")"
  done
}

show_windows() {
  prune
  echo
  if [[ ${#WIN_IDS[@]} -eq 0 ]]; then
    echo "Open Claude windows: none"
    return
  fi
  echo "Open Claude windows (${#WIN_IDS[@]}):"
  local i
  for i in "${!WIN_PATHS[@]}"; do
    printf "  [%d] %s\n" "$((i+1))" "$(basename "${WIN_PATHS[$i]}")"
  done
}

show_menu() {
  clear
  echo "============================================"
  echo "   Claude Launcher"
  echo "============================================"
  show_projects
  show_windows
  cat <<'LEGEND'

--------------------------------------------
  OPEN      1 2 3      open those projects
  BASE      base       open Claude in the Claude Projects folder
                       (to edit this launcher itself: aliases root/projects)
  NEW       new <name> create project + open Claude
  REMOVE    del <n>    remove project from list
  ADD       add <path> add existing folder to list
  REFRESH   refresh    ask about new folders, drop ones that are gone
  CLOSE     close <n>  close an open Claude window
  ADOPT     adopt      detect & manage claude windows opened by hand
  TILE      tile       re-tile all open windows
  SEND      send <monitor>  move all windows to monitor + set as priority
                       (main|1|2|...) → future new windows open there
  MENU      menu       toggle tiling the launcher menu window itself
  REF       ref        reopen the reference panel (ref off hides it)
  SWEEP     sweep      close leftover windows whose claude already exited
  EXIT      exit       close all Claude windows (launcher stays)
  EXIT ALL  exit all   close all windows + quit launcher
--------------------------------------------
LEGEND
}

# ---- Command handlers ------------------------------------------------------
do_open() {
  # Args are project numbers and/or folder paths.
  local -a paths=()
  local tok i
  for tok in "$@"; do
    if [[ "$tok" =~ ^[0-9]+$ ]]; then
      i=$((tok-1))
      if [[ $i -ge 0 && $i -lt ${#projects[@]} ]]; then
        paths+=("${projects[$i]}")
      else
        echo "  invalid project number: $tok"
      fi
    elif [[ -d "$tok" ]]; then
      paths+=("$tok")
    else
      echo "  not a number or folder: $tok"
    fi
  done
  if [[ ${#paths[@]} -eq 0 ]]; then
    echo "  nothing to open."
    return
  fi
  echo "  opening ${#paths[@]} window(s) and tiling..."
  open_projects "${paths[@]}"

  # Determine target monitor: use priority (from last `send`), or base terminal's monitor
  local displays_json target_monitor
  displays_json=$(get_displays_array)
  target_monitor=$(infer_target_monitor "$displays_json")

  if [[ -n "$target_monitor" ]]; then
    echo "    (tiling on monitor: $target_monitor)"
    retile_to_display "$target_monitor"
  else
    retile
  fi
  focus_control
}

# Open a Claude window in the Claude Projects base folder itself, so you can
# work on the launcher (or anything that lives at the top level) from a terminal.
do_open_base() {
  if [[ ! -d "$BASE_DIR" ]]; then
    echo "  base folder not found: $BASE_DIR"
    return
  fi
  echo "  opening Claude in the Claude Projects folder..."
  open_projects "$BASE_DIR"

  # Determine target monitor: use priority (from last `send`), or base terminal's monitor
  local displays_json target_monitor
  displays_json=$(get_displays_array)
  target_monitor=$(infer_target_monitor "$displays_json")

  if [[ -n "$target_monitor" ]]; then
    echo "    (tiling on monitor: $target_monitor)"
    retile_to_display "$target_monitor"
  else
    retile
  fi
  focus_control
}

# Manually re-scan for hand-opened claude windows and pull them into the grid.
do_adopt() {
  prune
  adopt_existing
  if [[ "$LAST_ADOPTED" -gt 0 ]]; then
    echo "  adopted $LAST_ADOPTED existing claude window(s); tiling..."
    retile
    focus_control
  else
    echo "  no un-managed claude windows found."
  fi
  show_windows
}

do_close() {
  prune
  local -a tokill=()
  local n i
  for n in "$@"; do
    [[ "$n" =~ ^[0-9]+$ ]] || { echo "  not a window number: $n"; continue; }
    i=$((n-1))
    if [[ $i -ge 0 && $i -lt ${#WIN_IDS[@]} ]]; then
      tokill+=("${WIN_IDS[$i]}")
    else
      echo "  no open window numbered: $n"
    fi
  done
  [[ ${#tokill[@]} -eq 0 ]] && return
  local wid
  for wid in "${tokill[@]}"; do
    close_window_safely "$wid"
  done
  prune
  retile
  focus_control
  show_windows
}

do_add() {
  local path="$1"
  if [[ -z "$path" ]]; then
    echo "  usage: add <folder path>"
    return
  fi
  if [[ ! -d "$path" ]]; then
    echo "  not a folder: $path"
    return
  fi
  # Drop a trailing slash so the path matches what `refresh` and the ignore
  # list store (a folder glob always yields it without one).
  [[ "$path" != "/" ]] && path="${path%/}"
  # Adding a folder by hand overrides an earlier no / `del`.
  unignore_path "$path"
  local p
  for p in "${projects[@]}"; do
    if [[ "$p" == "$path" ]]; then
      echo "  already in the list: $(basename "$path")"
      return
    fi
  done
  projects+=("$path")
  save_projects
  echo "  added: $(basename "$path")"
  show_projects
}

do_new() {
  local name="$*"
  if [[ -z "$name" ]]; then
    printf "  Project name: "
    IFS= read -r name
  fi
  name="${name#"${name%%[![:space:]]*}"}"
  name="${name%"${name##*[![:space:]]}"}"
  if [[ -z "$name" ]]; then
    echo "  no name given."
    return
  fi
  local path="$BASE_DIR/$name"
  if [[ -d "$path" ]]; then
    echo "  folder already exists: $name"
  else
    mkdir -p "$path" && echo "  created: $path"
  fi
  # Creating it by name overrides an earlier no / `del` for the same folder.
  unignore_path "$path"
  local p already=0
  for p in "${projects[@]}"; do
    [[ "$p" == "$path" ]] && already=1 && break
  done
  if [[ $already -eq 0 ]]; then
    projects+=("$path")
    save_projects
    echo "  added to project list."
  fi
  show_projects
  printf "  Open Claude in '%s' now? [Y/n] " "$name"
  local ans; IFS= read -r ans
  # bash 3.2 (what macOS ships) has no ${var,,} lowercasing -- it aborts the
  # whole shell with "bad substitution", which killed the launcher outright
  # the moment you answered this prompt. Use a plain case instead.
  case "$ans" in [nN]*) return ;; esac
  echo "  opening..."
  open_projects "$path"

  # Determine target monitor: use priority (from last `send`), or base terminal's monitor
  local displays_json target_monitor
  displays_json=$(get_displays_array)
  target_monitor=$(infer_target_monitor "$displays_json")

  if [[ -n "$target_monitor" ]]; then
    echo "    (tiling on monitor: $target_monitor)"
    retile_to_display "$target_monitor"
  else
    retile
  fi
  focus_control
}

do_del() {
  local n="$1"
  if [[ ! "$n" =~ ^[0-9]+$ ]]; then
    echo "  usage: del <project number>"
    return
  fi
  local i=$((n-1))
  if [[ $i -lt 0 || $i -ge ${#projects[@]} ]]; then
    echo "  no project numbered: $n"
    return
  fi
  local removed
  removed="$(basename "${projects[$i]}")"
  # Remember it, or the next `refresh` would offer the folder right back.
  ignore_path "${projects[$i]}"
  local -a NP=()
  local j
  for j in "${!projects[@]}"; do
    [[ "$j" -eq "$i" ]] && continue
    NP+=("${projects[$j]}")
  done
  projects=("${NP[@]}")
  save_projects
  echo "  removed: $removed"
  show_projects
}

# Collect top-level folders in BASE_DIR that are neither in the list nor on the
# ignore list into the global UNLISTED_DIRS array (full paths). Hidden folders
# never match the glob. Global rather than echoed for the same subshell reason
# as LAST_ADOPTED -- call it directly, never inside $(...).
find_unlisted_dirs() {
  UNLISTED_DIRS=()
  local dir found q
  for dir in "$BASE_DIR"/*/; do
    [[ -d "$dir" ]] || continue
    dir="${dir%/}"
    found=0
    for q in "${projects[@]}"; do
      [[ "$q" == "$dir" ]] && found=1 && break
    done
    [[ $found -eq 1 ]] && continue
    is_ignored "$dir" && continue
    UNLISTED_DIRS+=("$dir")
  done
}

# Drop tracked paths that no longer exist (e.g. after renaming or moving a
# project folder in Finder -- like fall2026 being reorganized into school),
# then ask about each unlisted, non-ignored folder in BASE_DIR: y adds it,
# anything else puts it on the ignore list so it's never asked about again.
# Nothing is ever added without a yes, because Claude sessions create scratch
# folders and sibling repos in BASE_DIR mid-work. Only the manual `refresh`
# runs this -- startup just prints a hint -- so a temporarily-unavailable folder
# (an unmounted drive, say) isn't silently dropped either. Results are reported
# via the global ADDED_NAMES/REMOVED_NAMES arrays (same side-channel pattern
# as LAST_ADOPTED for adopt_existing).
sync_projects() {
  ADDED_NAMES=()
  REMOVED_NAMES=()

  local -a NP=()
  local p
  for p in "${projects[@]}"; do
    if [[ -d "$p" ]]; then
      NP+=("$p")
    else
      REMOVED_NAMES+=("$(basename "$p")")
    fi
  done
  projects=("${NP[@]}")

  find_unlisted_dirs
  local dir name ans
  for dir in "${UNLISTED_DIRS[@]}"; do
    name="$(basename "$dir")"
    printf '  add "%s" to your list? [y/N] ' "$name"
    # A failed read (Ctrl-D, a stray signal) is not an answer: stop asking and
    # leave the remaining folders alone rather than ignoring them all.
    if ! IFS= read -r ans; then
      echo
      break
    fi
    case "$ans" in
      [yY]*)
        projects+=("$dir")
        ADDED_NAMES+=("$name")
        ;;
      *)
        ignore_path "$dir"
        ;;
    esac
  done

  if [[ ${#ADDED_NAMES[@]} -gt 0 || ${#REMOVED_NAMES[@]} -gt 0 ]]; then
    save_projects
  fi
}

# Manual `refresh` / `sync` command: prunes tracked paths that no longer exist,
# asks about new top-level folders, then prints a full report.
do_refresh() {
  sync_projects
  local n
  for n in "${REMOVED_NAMES[@]}"; do
    echo "  removed (folder no longer exists): $n"
  done
  for n in "${ADDED_NAMES[@]}"; do
    echo "  added: $n"
  done
  if [[ ${#ADDED_NAMES[@]} -eq 0 && ${#REMOVED_NAMES[@]} -eq 0 ]]; then
    echo "  project list already up to date."
  else
    echo "  refresh complete: ${#ADDED_NAMES[@]} added, ${#REMOVED_NAMES[@]} removed."
  fi
  show_projects
}

# Send all managed windows to a specific monitor and tile them there.
# target can be: "main" (built-in), "1" (leftmost), "2" (second), etc.
# Also sets this as the priority monitor for future new windows.
do_send_to_monitor() {
  local target="$1"
  if [[ -z "$target" ]]; then
    echo "  usage: send <main|1|2|...>"
    echo "    main = built-in screen"
    echo "    1    = leftmost external monitor"
    echo "    2    = second monitor (left to right)"
    echo "  example: send 1"
    return
  fi

  prune
  if [[ ${#WIN_IDS[@]} -eq 0 ]]; then
    echo "  no windows to move."
    return
  fi

  echo "  sending ${#WIN_IDS[@]} window(s) to monitor '$target' and tiling..."
  retile_to_display "$target"
  set_priority_monitor "$target"
  echo "  (future new windows will open on monitor '$target' until you send again)"
  focus_control
}

# Window tiling drives the macOS Accessibility API (System Events). If Terminal
# hasn't been granted Accessibility access, moving/resizing windows silently
# fails — so check once at startup and tell the user how to fix it.
check_accessibility() {
  local res
  res=$(osascript 2>/dev/null <<'OSA'
tell application "System Events" to tell process "Terminal"
  try
    get position of window 1
    return "ok"
  on error e number n
    return "err " & n
  end try
end tell
OSA
)
  if [[ "$res" != ok* ]]; then
    echo
    echo "  *** Accessibility permission needed to arrange windows ***"
    echo "      Enable Terminal under:"
    echo "        System Settings > Privacy & Security > Accessibility"
    echo "      then quit and relaunch this launcher."
    echo
  fi
}

# Claude Code reads and writes all over the disk, but it does NOT hold that
# permission itself -- it runs inside Terminal, and macOS attributes a CLI
# tool's file access to the app that launched it. So the grant that matters is
# Terminal's, and Terminal's grant is keyed to its bundle id
# (com.apple.Terminal), which never changes. A Claude Code update lands the new
# binary at a NEW path (~/.local/share/claude/versions/<ver>), so anything ever
# granted to a version PATH orphans itself on every update -- but Terminal's
# doesn't, which is why the working setup survives updates.
#
# Real probe, not a settings lookup: only a process with Full Disk Access can
# read the protected TCC database. If this read works, the permission is
# genuinely in effect right now.
check_full_disk_access() {
  if head -c 1 "/Library/Application Support/com.apple.TCC/TCC.db" >/dev/null 2>&1; then
    return
  fi
  echo
  echo "  *** Terminal does not have Full Disk Access ***"
  echo "      Claude will hit \"Operation not permitted\" reading your files."
  echo "      Enable Terminal under:"
  echo "        System Settings > Privacy & Security > Full Disk Access"
  echo "      then QUIT Terminal with Cmd-Q (not just close the window) and reopen."
  echo "      Heads-up: turning it on makes macOS restart Terminal, which restores"
  echo "      your old windows WITHOUT their claude sessions. Type 'sweep' here to"
  echo "      clear those leftovers."
  echo
  log_debug "startup: Full Disk Access probe FAILED (Terminal lacks FDA)"
}

# ---- Startup ---------------------------------------------------------------
seed_config_if_missing
load_projects

# Remember our own window so we can refocus it after opening/closing others.
# Identify the launcher's OWN window. This used to be `id of front window`,
# which is a guess: if anything else was frontmost at startup we would adopt the
# wrong id, and every "never touch the control window" guard downstream would
# protect a stranger while the sweep force-killed our own tty. Pin it to the tty
# this script is actually running on, and only fall back to the front window if
# that lookup fails.
_mytty=$(ps -p $$ -o tty= 2>/dev/null | tr -d ' ')
CONTROL_WID=$(osascript 2>/dev/null <<OSA
tell application "Terminal"
  set ids to {}
  try
    set ids to id of every window
  end try
  if class of ids is not list then set ids to {ids}
  repeat with i from 1 to count of ids
    set wid to item i of ids
    try
      if (tty of selected tab of window id wid) is "/dev/$_mytty" then return wid as text
    end try
  end repeat
  try
    return id of front window as text
  end try
  return ""
end tell
OSA
)

# If the launcher's own window opened in macOS fullscreen, drop it back to a
# normal floating window so the control panel doesn't take over a whole screen.
osascript >/dev/null 2>&1 <<'OSA'
tell application "System Events" to tell process "Terminal"
  try
    if (value of attribute "AXFullScreen" of window 1) is true then
      set value of attribute "AXFullScreen" of window 1 to false
    end if
  end try
end tell
OSA

check_accessibility
check_full_disk_access

# Open the reference panel before adopting anything, so the strip is occupied by
# the time the first `tile` runs. adopt_existing ignores it on its own (no
# `claude` process on its tty), so the ordering is safe either way — this just
# means the panel is there from the first frame rather than the second.
open_panel

# Adopt any claude windows that were already open before the launcher started,
# so they appear in the window list and can be managed straight away. We only
# register them here (no auto-tiling) to avoid rearranging windows you've
# already placed the instant you launch — type `tile` to fold them into the
# grid, or `adopt` again later for ones you open by hand afterwards.
adopt_existing
if [[ "$LAST_ADOPTED" -gt 0 ]]; then
  echo "  adopted $LAST_ADOPTED existing claude window(s) — type 'tile' to arrange them."
fi

# Opening/closing/tiling windows hands focus around, drops windows out of
# fullscreen, and resizes the launcher's own window. Any of that can deliver a
# stray signal (SIGHUP/SIGTERM/SIGPIPE/SIGWINCH) to this shell. With no handler,
# some of those signals would TERMINATE the launcher process while leaving the
# window open — exactly the "menu stops running but doesn't close" symptom.
# We catch them so they're logged and ignored instead of killing the REPL.
# Quitting is always done explicitly with `exit` / `exit all`.
trap 'log_debug "ignored SIGHUP";  true' SIGHUP
trap 'log_debug "ignored SIGTERM"; true' SIGTERM
trap 'log_debug "ignored SIGPIPE"; true' SIGPIPE

show_menu

# Startup never adds folders to the list on its own -- Claude sessions create
# scratch folders and sibling repos in BASE_DIR mid-work, and those aren't
# projects. Just mention any unlisted, non-ignored ones and let `refresh` ask.
# Printed after show_menu, whose `clear` would otherwise wipe it.
find_unlisted_dirs
if [[ ${#UNLISTED_DIRS[@]} -gt 0 ]]; then
  echo "  ${#UNLISTED_DIRS[@]} folder(s) in $(basename "$BASE_DIR") aren't in your list — type 'refresh' to review."
fi

# ---- Main REPL -------------------------------------------------------------
eof_streak=0
while true; do
  echo
  printf "claude> "
  if ! IFS= read -r line; then
    # `read` failed. This is NOT always a real quit: a signal that interrupts
    # the read (window juggling, terminal resize) or a brief tty hiccup also
    # lands here. The launcher is quit on purpose by typing `exit`/`exit all`,
    # so we don't let an incidental read failure terminate it.
    if [[ -t 0 ]]; then
      # stdin is still a live terminal -> treat as transient and re-prompt.
      # Only a deliberate, repeated Ctrl-D (5x) force-quits.
      eof_streak=$((eof_streak + 1))
      log_debug "read failed but stdin still a tty (streak=$eof_streak); continuing"
      if (( eof_streak >= 5 )); then
        echo; echo "  stdin closed — exiting launcher."
        break
      fi
      continue
    fi
    echo
    break   # stdin is genuinely gone (e.g. not a terminal) -> exit
  fi
  eof_streak=0

  # Trim leading whitespace, grab first word, keep the raw remainder.
  line="${line#"${line%%[![:space:]]*}"}"
  [[ -z "$line" ]] && show_menu && continue
  first="${line%%[[:space:]]*}"
  rest="${line#"$first"}"
  rest="${rest#"${rest%%[![:space:]]*}"}"   # ltrim remainder

  case "$first" in
    exit|quit|q)
      # `exit`     -> close all Claude windows, but keep the launcher.
      # `exit all` -> close all Claude windows AND quit the launcher.
      # Both now go through close_all_fleet_windows(), which also picks up
      # orphaned windows whose claude process already died (see the comment on
      # find_orphan_windows) -- previously those were silently left open.
      echo "  closing all Claude windows..."
      close_all_fleet_windows
      # Tolerant match: "all", "ALL", "all " all mean quit the launcher too.
      case "$(printf '%s' "$rest" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in
        all) close_control_and_exit ;;
      esac
      ;;
    sweep|cleanup)
      # Close only the leftover / dead-claude windows, leaving live sessions and
      # the launcher alone.
      prune
      adopt_existing
      find_orphan_windows
      if [[ ${#ORPHAN_IDS[@]} -eq 0 ]]; then
        echo "  no leftover Claude windows to sweep."
      else
        echo "  sweeping ${#ORPHAN_IDS[@]} leftover window(s):"
        for _i in "${!ORPHAN_IDS[@]}"; do
          echo "      - ${ORPHAN_NAMES[$_i]}"
          close_window_safely "${ORPHAN_IDS[$_i]}"
        done
        prune
      fi
      ;;
    help|h|\?)
      show_menu
      continue
      ;;
    tile|t|retile)
      retile
      focus_control
      ;;
    send|s)
      # shellcheck disable=SC2086
      do_send_to_monitor $rest
      ;;
    menu|m)
      # Toggle whether the launcher's own menu window is part of the grid.
      if [[ "$TILE_CONTROL" == "1" ]]; then
        TILE_CONTROL=0
        echo "  menu window tiling: OFF (menu window left free-floating)"
      else
        TILE_CONTROL=1
        echo "  menu window tiling: ON (menu window gets its own grid cell)"
      fi
      retile
      focus_control
      ;;
    ref|reference|panel)
      # `ref off` gives the strip back to the terminals for this session; `ref`
      # on its own reopens the panel, which also picks up any edits to the
      # markdown since it is re-rendered on open.
      if [[ "$rest" == "off" || "$rest" == "hide" ]]; then
        close_panel
        RESERVE_LEFT=0
        echo "  reference panel: OFF (terminals tile full width)"
      else
        RESERVE_LEFT="${CLAUDE_LAUNCH_RESERVE_LEFT:-400}"
        close_panel
        open_panel
        echo "  reference panel: ON (${RESERVE_LEFT}pt reserved on the left)"
      fi
      retile
      focus_control
      ;;
    close|c)
      # shellcheck disable=SC2086
      do_close $rest
      ;;
    adopt|scan|detect|register)
      do_adopt
      ;;
    new|create|n)
      do_new "$rest"
      ;;
    add|addproj|+)
      do_add "$rest"
      ;;
    refresh|sync)
      do_refresh
      ;;
    del|delete|rm|remove|-)
      do_del "$rest"
      ;;
    open|o)
      # shellcheck disable=SC2086
      do_open $rest
      ;;
    base|root|projects)
      do_open_base
      ;;
    *)
      if [[ "$first" =~ ^[0-9]+$ || -d "$first" ]]; then
        # shellcheck disable=SC2086
        do_open $line
      else
        echo "  unknown command: $first"
      fi
      ;;
  esac

  show_menu
done
