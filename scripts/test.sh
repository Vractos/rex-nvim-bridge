#!/usr/bin/env bash
# Run the plenary busted specs headless. Exit status: 0 when every spec passes.
#
# All state goes to a fresh temp dir: REX_BRIDGE_STATE (bridge files and log) and the
# XDG dirs (Neovim's own state), so a run never writes to ~/.local/state. The XDG data
# and config dirs are temp too: otherwise ~/.local/share/nvim/site lands on
# 'runtimepath', and a tree-sitter parser built for a newer Neovim breaks ftplugins on
# an older one ("ABI version mismatch"), so local runs would differ from CI.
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
export XDG_DATA_HOME="$tmp/xdg-data"
export XDG_CONFIG_HOME="$tmp/xdg-config"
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
mkdir -p "$REX_BRIDGE_STATE" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME"

cd "$repo"
output="$tmp/output.log"
set +e
nvim --headless --noplugin -u tests/minimal_init.lua \
  -c "PlenaryBustedDirectory tests/ { minimal_init = 'tests/minimal_init.lua', sequential = true, timeout = 60000 }" \
  2>&1 | tee "$output"
status=${PIPESTATUS[0]}
set -e

# Gotcha: when a spec file hangs (e.g. on a prompt) until plenary's timeout, plenary
# drops it without printing a summary and can still exit 0, so its specs silently never
# ran. Every scheduled file must print exactly one summary.
# Count occurrences, not line starts: Neovim's own messages (":w" output) can end up
# on the same line as a "Scheduling:" line.
scheduled=$(sed 's/\x1b\[[0-9;]*m//g' "$output" | grep -o 'Scheduling: ' | wc -l | tr -d ' ')
summaries=$(sed 's/\x1b\[[0-9;]*m//g' "$output" | grep -o 'Errors : ' | wc -l | tr -d ' ')
if [ "$scheduled" -ne "$summaries" ]; then
  echo "test.sh: $scheduled spec files scheduled but only $summaries reported results (a file hung or crashed)" >&2
  exit 1
fi
exit "$status"
