#!/usr/bin/env bash
# Run the plenary busted specs headless. Exit status: 0 when every spec passes.
#
# All state goes to a fresh temp dir: REX_BRIDGE_STATE (bridge files and log) and the
# XDG dirs (Neovim's own state), so a run never writes to ~/.local/state.
# Every REX_* variable is unset, so no spec (and no setup() that starts the event
# stream) can reach the real Rex server. The read-only integration spec runs only
# with REX_BRIDGE_INTEGRATION=1 (it then keeps REX_BLOCK and REX_SERVER).
set -euo pipefail

if [ "${REX_BRIDGE_INTEGRATION:-}" != 1 ]; then
  for name in $(compgen -e | grep '^REX_' || true); do
    unset "$name"
  done
fi

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/rex-bridge-test.XXXXXX")"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

export REX_BRIDGE_STATE="$tmp/state"
export XDG_STATE_HOME="$tmp/xdg-state"
export XDG_CACHE_HOME="$tmp/xdg-cache"
# plenary.nvim: $PLENARY_DIR, else lazy.nvim's copy, else a shallow clone in .deps/
# (git ignores it; delete it to get a fresh clone).
if [ -z "${PLENARY_DIR:-}" ]; then
  PLENARY_DIR="$HOME/.local/share/nvim/lazy/plenary.nvim"
  if [ ! -d "$PLENARY_DIR" ]; then
    PLENARY_DIR="$repo/.deps/plenary.nvim"
    if [ ! -d "$PLENARY_DIR" ]; then
      echo "test.sh: cloning plenary.nvim into $PLENARY_DIR" >&2
      mkdir -p "$repo/.deps"
      git clone --quiet --depth 1 https://github.com/nvim-lua/plenary.nvim "$PLENARY_DIR"
    fi
  fi
fi
export PLENARY_DIR
mkdir -p "$REX_BRIDGE_STATE" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

cd "$repo"
nvim --headless --noplugin -u tests/minimal_init.lua \
  -c "PlenaryBustedDirectory tests/ { minimal_init = 'tests/minimal_init.lua', sequential = true, timeout = 60000 }"
