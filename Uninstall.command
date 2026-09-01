#!/bin/bash
#
# Uninstall.command — remove the Claude Launcher from this Mac.
#
# Removes the app, the installed engine, the config, and the alias line.
# Leaves your project FOLDERS and your saved project list completely alone.

set -u
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
info() { printf '  • %s\n' "$*"; }

printf '\033[1m%s\033[0m\n' "Claude Launcher — uninstall"

# App (either location)
for APP in "/Applications/Claude Launcher.app" "$HOME/Applications/Claude Launcher.app"; do
  if [[ -d "$APP" ]]; then rm -rf "$APP" && ok "Removed $APP"; fi
done

# Engine + config
[[ -d "$HOME/.claude-launcher" ]] && rm -rf "$HOME/.claude-launcher" && ok "Removed ~/.claude-launcher"
[[ -f "$HOME/.config/claude-launcher.conf" ]] && rm -f "$HOME/.config/claude-launcher.conf" && ok "Removed config"

# Alias line from shell rc files
for rc in "$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile"; do
  if [[ -f "$rc" ]] && grep -qF "alias claude-all=" "$rc"; then
    tmp="$(mktemp)"
    grep -vF "alias claude-all=" "$rc" | grep -v '^# Claude Launcher$' > "$tmp"
    cat "$tmp" > "$rc"; rm -f "$tmp"
    ok "Removed alias from $(basename "$rc")"
  fi
done

echo
info "Kept on purpose: your projects folder and ~/.claude-launch-projects.txt"
info "(your saved list). Delete those by hand if you want them gone too."
echo
