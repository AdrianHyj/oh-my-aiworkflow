#!/bin/sh
# Idempotent installer for oh-my-aiworkflow (Rex-native Lua v2)
# Sets up ~/.config/rex/init.lua and ~/.local/bin/wf.
# Safe to inspect first with --dry-run.
set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REX_CFG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/rex"
REX_INIT="$REX_CFG_DIR/init.lua"
BIN_DIR="$HOME/.local/bin"
DRY_RUN=0

if [ "${1:-}" = "--dry-run" ]; then
  DRY_RUN=1
fi

LINE="dofile(\"$REPO_ROOT/rex/init.lua\") -- oh-my-aiworkflow"

echo "Repo root: $REPO_ROOT"
echo "Rex init : $REX_INIT"
echo "CLI link : $BIN_DIR/wf -> $REPO_ROOT/bin/wf"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "(dry-run: no changes made)"
  exit 0
fi

mkdir -p "$REX_CFG_DIR" "$BIN_DIR"
ln -sf "$REPO_ROOT/bin/wf" "$BIN_DIR/wf"

# Remove legacy broken v1 symlinks if they point to removed v1 files inside REPO_ROOT
for legacy_link in "$BIN_DIR/aiw" "$HOME/.claude/skills/aiw"; do
  if [ -L "$legacy_link" ] && [ ! -e "$legacy_link" ]; then
    rm -f "$legacy_link"
    echo "Removed obsolete v1 symlink: $legacy_link"
  fi
done

if [ -f "$REX_INIT" ] && grep -Fq -- "-- oh-my-aiworkflow" "$REX_INIT"; then
  if grep -Fqx -- "$LINE" "$REX_INIT"; then
    echo "Rex init already points to $REPO_ROOT/rex/init.lua; leaving as-is."
  else
    tmp_init="$REX_INIT.tmp.$$"
    awk -v newline="$LINE" '
      index($0, "-- oh-my-aiworkflow") > 0 {
        if (!replaced) { print newline; replaced = 1 }
        next
      }
      { print }
    ' "$REX_INIT" > "$tmp_init"
    mv "$tmp_init" "$REX_INIT"
    echo "Updated loader line in $REX_INIT -> $REPO_ROOT/rex/init.lua"
  fi
else
  printf '\n%s\n' "$LINE" >> "$REX_INIT"
  echo "Appended loader line to $REX_INIT"
fi

rex config check
echo "Run 'rex config reload' to activate the actions."
