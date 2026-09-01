#!/bin/bash
#
# install.sh — set up the Claude Launcher on this Mac.
#
# Safe to run more than once (idempotent): re-running just refreshes the
# installed files. Run it by double-clicking, or from Terminal:
#
#     cd "<this folder>"
#     bash install.sh
#
# What it does:
#   1. Installs the launcher engine to ~/.claude-launcher/claude-launch.command
#   2. Writes ~/.config/claude-launcher.conf with your chosen projects folder
#   3. Adds a `claude-all` alias to your shell so you can launch from the CLI
#   4. Builds a "Claude Launcher.app" (with the custom icon) so you can launch
#      it like any other app — from Spotlight, Launchpad, or the Dock
#   5. Checks that the `claude` CLI is installed and explains the one-time
#      macOS permissions the window-tiling needs
#
# It does NOT touch any of your existing files beyond appending one alias line
# to your shell rc (and only if that line isn't already there).

set -u

# Resolve this script's own folder so we can find the bundled engine + icon
# regardless of where the package was unzipped.
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ENGINE_SRC="$SRC_DIR/claude-launch.command"
ICON_SRC="$SRC_DIR/icon.icns"

INSTALL_DIR="$HOME/.claude-launcher"
ENGINE_DST="$INSTALL_DIR/claude-launch.command"
CONF_DIR="$HOME/.config"
CONF="$CONF_DIR/claude-launcher.conf"

# ---- pretty output ---------------------------------------------------------
bold()  { printf '\033[1m%s\033[0m\n' "$*"; }
ok()    { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn()  { printf '  \033[33m!\033[0m %s\n' "$*"; }
info()  { printf '  • %s\n' "$*"; }
step()  { printf '\n\033[1m%s\033[0m\n' "$*"; }

# Read one line into the named variable. Prefer the real terminal so prompts
# work even when this script is launched in odd ways; fall back to stdin so the
# installer can also be driven non-interactively. Never hangs: a failed read
# just leaves the default in place.
ask() {
  local __var="$1" __ans=""
  # Try the real terminal first (works even if stdin is piped). If it isn't
  # usable (no controlling tty), fall back to stdin. The 2>/dev/null hides the
  # harmless "Device not configured" when /dev/tty exists but can't be opened.
  if ! { IFS= read -r __ans < /dev/tty; } 2>/dev/null; then
    IFS= read -r __ans 2>/dev/null || __ans=""
  fi
  printf -v "$__var" '%s' "$__ans"
}

clear 2>/dev/null || true
bold "============================================"
bold "   Claude Launcher — installer"
bold "============================================"

# ---- 0) sanity: required files present -------------------------------------
if [[ ! -f "$ENGINE_SRC" ]]; then
  echo "ERROR: can't find claude-launch.command next to this installer."
  echo "Make sure you unzipped the whole folder and run install.sh from inside it."
  exit 1
fi

# ---- 1) choose the projects folder -----------------------------------------
step "1) Where should your Claude projects live?"
DEFAULT_BASE="$HOME/Documents/Claude Projects"
info "Press Return to use the default, or type a different folder path."
printf "  Projects folder [%s]: " "$DEFAULT_BASE"
ask BASE_INPUT
BASE_DIR="${BASE_INPUT:-$DEFAULT_BASE}"
# Expand a leading ~ if the user typed one.
BASE_DIR="${BASE_DIR/#\~/$HOME}"
mkdir -p "$BASE_DIR" && ok "Using: $BASE_DIR"

# ---- 2) keep permission prompts on or off? ---------------------------------
step "2) Run Claude with permission prompts skipped?"
info "Each window can auto-skip Claude's per-action confirmations (faster, but"
info "Claude acts without asking). You can change this later in $CONF."
printf "  Skip permission prompts? [Y/n]: "
ask SKIP_ANS
if [[ "$(printf '%s' "$SKIP_ANS" | tr '[:upper:]' '[:lower:]')" == "n" ]]; then
  CLAUDE_CMD="claude"
  ok "Permission prompts will stay ON."
else
  CLAUDE_CMD="claude --dangerously-skip-permissions"
  ok "Permission prompts will be skipped."
fi

# ---- 3) install the engine -------------------------------------------------
step "3) Installing the launcher engine"
mkdir -p "$INSTALL_DIR"
cp "$ENGINE_SRC" "$ENGINE_DST"
chmod +x "$ENGINE_DST"
# Clear the "downloaded from the internet" quarantine flag so double-clicking
# the .command doesn't trip Gatekeeper.
xattr -dr com.apple.quarantine "$ENGINE_DST" 2>/dev/null || true
ok "Engine: $ENGINE_DST"

# ---- 4) write the config ---------------------------------------------------
step "4) Saving your settings"
mkdir -p "$CONF_DIR"
cat > "$CONF" <<EOF
# Claude Launcher settings (written by install.sh on $(date '+%Y-%m-%d')).
# Edit these freely; they're picked up next time the launcher starts.
CLAUDE_LAUNCH_BASE="$BASE_DIR"
CLAUDE_LAUNCH_CMD="$CLAUDE_CMD"
EOF
ok "Config: $CONF"

# ---- 5) shell alias --------------------------------------------------------
step "5) Adding the 'claude-all' command to your shell"
ALIAS_LINE="alias claude-all=\"$ENGINE_DST\""
add_alias_to() {
  local rc="$1"
  [[ -e "$rc" ]] || touch "$rc"
  if grep -qF "alias claude-all=" "$rc" 2>/dev/null; then
    # Replace any existing claude-all alias so it points at this install.
    local tmp; tmp="$(mktemp)"
    grep -vF "alias claude-all=" "$rc" > "$tmp"
    printf '%s\n' "$ALIAS_LINE" >> "$tmp"
    cat "$tmp" > "$rc"; rm -f "$tmp"
    ok "Updated alias in $(basename "$rc")"
  else
    printf '\n# Claude Launcher\n%s\n' "$ALIAS_LINE" >> "$rc"
    ok "Added alias to $(basename "$rc")"
  fi
}
# zsh is the macOS default; cover bash too in case they use it.
add_alias_to "$HOME/.zshrc"
[[ -e "$HOME/.bashrc" || -e "$HOME/.bash_profile" ]] && add_alias_to "$HOME/.bashrc"
info "Open a NEW Terminal tab to use it, then just type:  claude-all"

# ---- 6) build the app ------------------------------------------------------
step "6) Building the Claude Launcher app"
APP_NAME="Claude Launcher.app"
# Normally install to /Applications (writable by admins on a normal Mac), with a
# per-user ~/Applications fallback if it isn't. CLAUDE_LAUNCHER_APP_DIR overrides
# the destination entirely — used by the test harness so a test run can't touch
# the real app.
if [[ -n "${CLAUDE_LAUNCHER_APP_DIR:-}" ]]; then
  APP_DIR="$CLAUDE_LAUNCHER_APP_DIR"
  mkdir -p "$(dirname "$APP_DIR")"
else
  APP_DIR="/Applications/$APP_NAME"
  if [[ ! -w "/Applications" ]]; then
    APP_DIR="$HOME/Applications/$APP_NAME"
    mkdir -p "$HOME/Applications"
    warn "/Applications isn't writable; installing to ~/Applications instead."
  fi
fi
rm -rf "$APP_DIR"

# The applet just opens the installed .command in Terminal. We deliberately use
# `do shell script "open ..."` (NOT `tell application "Terminal"`) so macOS
# doesn't pop an Automation-consent prompt just to launch the window.
APPLET_SRC="$(mktemp -t claude-launcher-applet).applescript"
cat > "$APPLET_SRC" <<EOF
property launcherPath : "$ENGINE_DST"
on run
	launchIt()
end run
on reopen
	launchIt()
end reopen
on launchIt()
	do shell script "open " & quoted form of launcherPath
end launchIt
EOF

if osacompile -o "$APP_DIR" "$APPLET_SRC" 2>/dev/null; then
  # Swap in the custom icon (osacompile ships a generic applet icon).
  if [[ -f "$ICON_SRC" ]]; then
    cp "$ICON_SRC" "$APP_DIR/Contents/Resources/applet.icns"
  fi
  # Re-sign ad-hoc. osacompile signs the app, but replacing the icon breaks that
  # signature's "sealed resource" check. On Apple Silicon a broken/invalid
  # signature can make macOS refuse to launch the app ("app is damaged"), so we
  # re-seal it with a valid ad-hoc signature (the `-` identity). This is what
  # makes a locally-built, unsigned app launch cleanly without a developer cert.
  if codesign --force --sign - "$APP_DIR" 2>/dev/null && \
     codesign --verify "$APP_DIR" 2>/dev/null; then
    ok "App signed (ad-hoc) and signature verified."
  else
    warn "Couldn't re-sign the app. It will probably still run; if macOS says"
    warn "it's 'damaged', run:  codesign --force --sign - \"$APP_DIR\""
  fi
  # Nudge Finder/Dock to refresh the icon and the app's mod/registration.
  touch "$APP_DIR"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "$APP_DIR" 2>/dev/null || true
  ok "App: $APP_DIR"
else
  warn "Couldn't build the app (osacompile failed). The 'claude-all' command"
  warn "and double-clicking $ENGINE_DST still work."
fi
rm -f "$APPLET_SRC"

# ---- 7) check the claude CLI -----------------------------------------------
step "7) Checking the Claude Code CLI"
# Use a login shell so we see the same PATH the launcher's windows will use.
if command -v claude >/dev/null 2>&1 || \
   /bin/zsh -lc 'command -v claude' >/dev/null 2>&1; then
  ok "'claude' is installed."
else
  warn "'claude' was NOT found on your PATH."
  warn "The launcher opens windows that run 'claude', so install Claude Code first:"
  warn "    https://docs.claude.com/en/docs/claude-code/setup"
  warn "(Quick option:  curl -fsSL https://claude.ai/install.sh | bash )"
fi

# ---- 8) permissions note ---------------------------------------------------
step "8) One-time macOS permission (needed for window tiling)"
info "Tiling moves/resizes Terminal windows via the Accessibility API. The very"
info "first time you tile, macOS will ask you to grant Terminal access — or you"
info "can enable it now:"
info "    System Settings ▸ Privacy & Security ▸ Accessibility ▸ enable Terminal"
info "You may also get a one-time 'Terminal wants to control System Events'"
info "prompt — click OK. After granting Accessibility, quit & reopen Terminal."

# ---- done ------------------------------------------------------------------
step "Done! 🎉"
info "Launch it any of these ways:"
info "  • Spotlight / Launchpad / Dock:  \"Claude Launcher\""
info "  • Terminal command:              claude-all   (open a new tab first)"
info "  • Double-click:                  $ENGINE_DST"
echo
info "Inside the launcher, type 'new <name>' to create a project, a number to"
info "open one, and 'tile' to arrange the windows. Type 'help' for everything."
echo
