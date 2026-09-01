#!/bin/bash
#
# Diagnose.command — health check for the Claude Launcher install.
#
# Run it any of these ways:
#   • Double-click it (or, if macOS blocks that: type `bash ` in Terminal and
#     drag this file in, then press Return).
#   • Ask Claude Code to run it:  "run Diagnose.command and fix whatever fails"
#
# It only READS your system and prints a report — it changes nothing. Every
# failed check prints a FIX hint. For full repair steps, see
# DEBUG-WITH-CLAUDE.md (sitting next to this file).

# Never abort on a single failing probe; we want the whole report.
set +e

# ---- load settings (same logic the launcher uses) --------------------------
CONF="$HOME/.config/claude-launcher.conf"
# shellcheck source=/dev/null
[ -f "$CONF" ] && . "$CONF"
BASE_DIR="${CLAUDE_LAUNCH_BASE:-$HOME/Documents/Claude Projects}"
CLAUDE_CMD="${CLAUDE_LAUNCH_CMD:-claude --dangerously-skip-permissions}"
# Where the engine actually lives. Two supported layouts:
#   (a) installer layout  -> ~/.claude-launcher/claude-launch.command
#   (b) repo layout       -> the terminalmanagement git repo, reached through
#                            the ~/claude-launch.command symlink
# Resolve (a) first, then fall back to (b), then to this script's own folder.
# Getting this wrong used to print "engine NOT installed / app points at the
# WRONG engine path" and tell you to re-run the installer -- which would
# overwrite the repo copy and throw away any fixes made there.
ENGINE="$HOME/.claude-launcher/claude-launch.command"
ENGINE_LAYOUT="installer"
if [ ! -f "$ENGINE" ]; then
  for cand in "$HOME/claude-launch.command" "$(cd "$(dirname "$0")" && pwd)/claude-launch.command"; do
    if [ -e "$cand" ]; then
      ENGINE="$cand"
      ENGINE_LAYOUT="repo"
      break
    fi
  done
fi
ENGINE_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$ENGINE" 2>/dev/null || echo "$ENGINE")
PROJ_LIST="$HOME/.claude-launch-projects.txt"
DEBUG_LOG="$HOME/.claude-launch-debug.log"

PASS=0; FAIL=0; WARN=0
pass() { printf '  \033[32m✓ PASS\033[0m  %s\n' "$1"; PASS=$((PASS+1)); }
fail() { printf '  \033[31m✗ FAIL\033[0m  %s\n' "$1"; FAIL=$((FAIL+1));
         [ -n "${2:-}" ] && printf '          \033[33mFIX:\033[0m %s\n' "$2"; }
warn() { printf '  \033[33m! WARN\033[0m  %s\n' "$1"; WARN=$((WARN+1));
         [ -n "${2:-}" ] && printf '          %s\n' "$2"; }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$1"; }

clear 2>/dev/null || true
printf '\033[1m===== Claude Launcher — diagnostic =====\033[0m\n'

# ---- 0) environment --------------------------------------------------------
hdr "Environment"
printf '  macOS %s  (build %s),  arch %s\n' \
  "$(sw_vers -productVersion 2>/dev/null)" "$(sw_vers -buildVersion 2>/dev/null)" "$(uname -m)"
printf '  HOME=%s\n' "$HOME"
printf '  Projects folder (BASE_DIR): %s\n' "$BASE_DIR"
printf '  Per-window command:         %s\n' "$CLAUDE_CMD"

# ---- 1) config -------------------------------------------------------------
hdr "1. Settings file"
if [ -f "$CONF" ]; then pass "config present: $CONF"
else warn "no config at $CONF" "Defaults are being used. Re-run the installer to create it."; fi

# ---- 2) engine -------------------------------------------------------------
hdr "2. Launcher engine"
if [ -f "$ENGINE" ]; then
  if [ "$ENGINE_LAYOUT" = repo ]; then
    pass "engine found (repo layout): $ENGINE_REAL"
  else
    pass "engine installed: $ENGINE"
  fi
  [ -x "$ENGINE" ] && pass "engine is executable" \
    || fail "engine not executable" "chmod +x \"$ENGINE\""
  if bash -n "$ENGINE" 2>/dev/null; then pass "engine passes bash syntax check"
  else fail "engine has a bash syntax error" "Re-run the installer to reinstall a clean copy."; fi
  if xattr "$ENGINE" 2>/dev/null | grep -q com.apple.quarantine; then
    fail "engine is quarantined (Gatekeeper may block it)" "xattr -dr com.apple.quarantine \"$ENGINE\""
  else pass "engine is not quarantined"; fi
else
  fail "engine NOT installed at $ENGINE" "Run the installer (see DEBUG-WITH-CLAUDE.md → 'Reinstall')."
fi

# ---- 3) projects folder + list --------------------------------------------
hdr "3. Projects folder & list"
[ -d "$BASE_DIR" ] && pass "projects folder exists: $BASE_DIR" \
  || fail "projects folder missing: $BASE_DIR" "mkdir -p \"$BASE_DIR\""
if [ -f "$PROJ_LIST" ]; then pass "project list present ($(grep -c . "$PROJ_LIST" 2>/dev/null) entries)"
else warn "no saved project list at $PROJ_LIST" "Normal before first run; the launcher seeds it on first start."; fi

# ---- 4) shell alias --------------------------------------------------------
hdr "4. 'claude-all' shell alias"
if grep -qsF "alias claude-all=" "$HOME/.zshrc"; then pass "alias defined in ~/.zshrc"
else warn "no 'claude-all' alias in ~/.zshrc" "Optional (the app works without it). Re-run installer to add it."; fi

# ---- 5) the app ------------------------------------------------------------
hdr "5. Claude Launcher.app"
APP=""
for cand in "/Applications/Claude Launcher.app" "$HOME/Applications/Claude Launcher.app"; do
  [ -d "$cand" ] && { APP="$cand"; break; }
done
if [ -n "$APP" ]; then
  pass "app found: $APP"
  # signature (Apple Silicon refuses an invalid signature -> 'app is damaged')
  if codesign --verify "$APP" 2>/dev/null; then pass "app signature is valid"
  else fail "app signature INVALID (may say 'app is damaged' on Apple Silicon)" \
            "codesign --force --sign - \"$APP\""; fi
  # quarantine
  if xattr "$APP" 2>/dev/null | grep -q com.apple.quarantine; then
    fail "app is quarantined" "xattr -dr com.apple.quarantine \"$APP\""
  else pass "app is not quarantined"; fi
  # does it point at the installed engine?
  LP=$(osadecompile "$APP/Contents/Resources/Scripts/main.scpt" 2>/dev/null \
        | sed -n 's/.*launcherPath : "\(.*\)".*/\1/p' | head -1)
  # Accept the engine path itself OR anything that resolves to the same file
  # (the repo layout goes through the ~/claude-launch.command symlink).
  LP_REAL=""
  [ -n "$LP" ] && LP_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$LP" 2>/dev/null || echo "$LP")
  if [ "$LP" = "$ENGINE" ] || { [ -n "$LP_REAL" ] && [ "$LP_REAL" = "$ENGINE_REAL" ]; }; then
    pass "app points at the engine ($LP)"
  else
    fail "app points at the WRONG engine path: ${LP:-<none>}" \
         "Expected something resolving to $ENGINE_REAL. Repoint the app rather than re-running the installer if you have local fixes in the repo copy."
  fi
else
  warn "no Claude Launcher.app found" "Re-run the installer to build it (or use the 'claude-all' command / double-click the engine)."
fi

# ---- 6) claude CLI ---------------------------------------------------------
hdr "6. Claude Code CLI"
if /bin/zsh -lc 'command -v claude' >/dev/null 2>&1 || command -v claude >/dev/null 2>&1; then
  CV=$(/bin/zsh -lc 'claude --version' 2>/dev/null | head -1)
  pass "claude on PATH${CV:+  ($CV)}"
else
  fail "'claude' not found on your PATH" \
       "Install: curl -fsSL https://claude.ai/install.sh | bash  — then run 'claude' once to sign in."
fi

# ---- 7) Accessibility (needed for tiling) ----------------------------------
hdr "7. Accessibility permission (window tiling)"
AX=$(osascript 2>/dev/null <<'OSA'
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
if [ "$AX" = ok ]; then
  pass "Terminal has Accessibility access (tiling can move windows)"
else
  fail "Terminal lacks Accessibility access (tiling will do nothing)" \
       "System Settings ▸ Privacy & Security ▸ Accessibility ▸ enable Terminal, then quit & reopen Terminal."
fi

# ---- 8) Full Disk Access ---------------------------------------------------
# Claude Code reads and writes all over the disk. It does NOT hold that
# permission itself: it runs inside Terminal, and macOS attributes a CLI tool's
# file access to the app that launched it, so the grant that matters is
# Terminal's. This is also why a Claude Code update can't take it away --
# Terminal's grant is keyed to its bundle id (com.apple.Terminal), whereas
# claude updates land at a NEW path (~/.local/share/claude/versions/<ver>)
# every time. Anything keyed to a version path orphans itself on update;
# Terminal's grant never does.
#
# The check is a real probe, not a settings lookup: only a process with Full
# Disk Access can read the protected TCC database, so if that read works, the
# permission is genuinely in effect right now.
hdr "8. Full Disk Access (Terminal)"
if head -c 1 "/Library/Application Support/com.apple.TCC/TCC.db" >/dev/null 2>&1; then
  pass "Full Disk Access is working (protected system files are readable)"
  for d in "$HOME/Library/Mail" "$HOME/Library/Messages" "$HOME/Desktop" "$HOME/Downloads" "$BASE_DIR"; do
    [ -e "$d" ] || continue
    ls "$d" >/dev/null 2>&1 || warn "cannot list $d" "unexpected — re-check Full Disk Access for Terminal"
  done
else
  fail "Terminal does NOT have Full Disk Access — Claude will hit 'Operation not permitted'" \
       "System Settings ▸ Privacy & Security ▸ Full Disk Access ▸ enable Terminal, then QUIT Terminal with Cmd-Q (not just close the window) and reopen. Note: enabling it makes macOS restart Terminal, which restores your old windows WITHOUT their claude sessions — type 'sweep' in the launcher to clear those."
fi

# Heads-up if claude is running from a version path that has its own stale,
# switched-off entries — harmless, but it is what makes people think an update
# broke their permissions.
CLAUDE_BIN=$(command -v claude 2>/dev/null)
if [ -n "$CLAUDE_BIN" ]; then
  REAL_BIN=$(readlink "$CLAUDE_BIN" 2>/dev/null || echo "$CLAUDE_BIN")
  SIGID=$(codesign -dv "$REAL_BIN" 2>&1 | sed -n 's/^Identifier=//p')
  if [ "$SIGID" = "com.anthropic.claude-code" ]; then
    pass "claude is signed with a stable identity (com.anthropic.claude-code) — updates keep it trusted"
  elif [ -n "$SIGID" ]; then
    warn "claude signing identity is '$SIGID' (expected com.anthropic.claude-code)"
  else
    warn "claude binary is unsigned or unreadable" "$REAL_BIN"
  fi
fi

# ---- 9) recent crash/debug log --------------------------------------------
hdr "9. Recent launcher log (last 5 lines, if any)"
if [ -s "$DEBUG_LOG" ]; then tail -5 "$DEBUG_LOG" | sed 's/^/  /'
else printf '  (empty — nothing logged, which is normal)\n'; fi

# ---- summary ---------------------------------------------------------------
hdr "Summary"
printf '  \033[32m%d passed\033[0m, \033[31m%d failed\033[0m, \033[33m%d warnings\033[0m\n' "$PASS" "$FAIL" "$WARN"
if [ "$FAIL" -eq 0 ]; then
  printf '  Looks healthy. If tiling still misbehaves, see DEBUG-WITH-CLAUDE.md → "Tiling".\n'
else
  printf '  Apply the FIX lines above. For anything unclear, open Claude Code in this\n'
  printf '  folder and say:  "read DEBUG-WITH-CLAUDE.md and fix my Claude Launcher install".\n'
fi
echo
