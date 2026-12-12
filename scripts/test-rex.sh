#!/usr/bin/env bash
# Drives a scratch Rex server on macOS: it needs Rex installed (the `rex` binary, or
# REX_BIN), jq, and /usr/bin/perl. It does not run without Rex, and it is not part of
# scripts/test.sh.
#
# Scratch-server suite for the Rex module rex/rex_bridge.lua and rex/rex_bridge/*.lua.
# The bridge_panel tests are in scripts/lib/rex-panels.inc.sh, the agent tests
# (bridge_focus, and a headless Neovim with the plugin against stub Claude panes) in
# scripts/lib/rex-agents.inc.sh, the send tests (sending from a headless Neovim to a
# stub Claude) in scripts/lib/rex-send.inc.sh; all are sourced from here and refuse to
# run on their own.
#
# It starts its OWN Rex server (same rex binary, own socket, own state and config)
# and never talks to the user's real server:
#   * every REX_* variable is unset in this script, and every rex command runs under
#     `env -i` with only HOME and PATH (plus REX_BRIDGE_STATE, and
#     REX_NVIM_BRIDGE_DIR = this checkout, where the snippet finds the module);
#   * every client command passes -S unix://<scratch>/rex.sock --autostart=false;
#   * before each `rex config reload`, the instance id and pid of the server we
#     reach are compared with the scratch server's.
# The scratch server is stopped by its exact PID and the scratch dir removed on exit.
# Panel programs are stubs (Perl scripts named lazygit and claude in <scratch>/bin,
# passed with the test-only bin_dir arg); each logs its PID, and the suite checks that
# none outlives the scratch server. If lazygit is installed, one test runs the real
# Lazygit with lazygit/bridge.yml in a scratch pane on a scratch git repo.
#
# Gotcha: `rex do FILE` (script mode) has APIs that config actions do not (rex.sleep,
# rex.after, rex.wait, ...), so the module is only meaningful when loaded as a config
# by a server.
#
# Env: REX_BRIDGE_SCRATCH_ROOT  parent dir for the scratch dir (default <repo>/.scratch,
#                               which .gitignore ignores; keep it short: the socket
#                               path must stay under 100 bytes)
#      REX_BIN                  absolute path of rex (default: rex on PATH)
# Exit status: 0 when every assertion passes. Runs on macOS /bin/bash 3.2.
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
real_home="$HOME"
real_state="$real_home/.local/state/rex-nvim-bridge"
SAFE_PATH="/usr/bin:/bin:/usr/sbin:/sbin"

# Read our own settings first: the loop below also unsets REX_BIN and
# REX_BRIDGE_SCRATCH_ROOT.
rex_bin="${REX_BIN:-$(command -v rex || true)}"
root="${REX_BRIDGE_SCRATCH_ROOT:-$repo/.scratch}"
# Unset every REX_* variable (REX_SERVER and REX_BLOCK point at the real server).
for name in $(compgen -e | grep '^REX_' || true); do
  unset "$name"
done

die() {
  echo "ABORT $*" >&2
  exit 2
}

case "$rex_bin" in
  /*) ;;
  *) die "rex not found as an absolute path (got '$rex_bin'); set REX_BIN" ;;
esac
JQ="$(command -v jq || true)"
[ -n "$JQ" ] || die "jq is required"
PERL=/usr/bin/perl
[ -x "$PERL" ] || die "$PERL is required (timing)"

root_created=no
if [ ! -d "$root" ]; then
  mkdir -p "$root" || die "cannot create scratch root $root"
  root_created=yes
fi
# Resolve symlinks (/tmp -> /private/tmp) so the path checks below compare real paths.
root_real="$(cd "$root" && pwd -P)" || die "cannot resolve scratch root $root"
[ -n "$root_real" ] || die "empty real path for scratch root $root"
scratch_made="$(mktemp -d "$root_real/rbt.XXXXXX")" || die "mktemp failed under $root_real"

# True only for a dir named rbt.XXXXXX directly under the real scratch root. The one
# `rm -rf` in this script runs only when this holds (cleanup below).
is_our_scratch() {
  case "$1" in
    "$root_real"/rbt.[!/][!/][!/][!/][!/][!/]) [ -d "$1" ] ;;
    *) return 1 ;;
  esac
}

scratch="$(cd "$scratch_made" && pwd -P)" || scratch=""
if ! is_our_scratch "$scratch"; then
  # rmdir only removes an empty dir, so this cannot delete anything else.
  rmdir "$scratch_made" || echo "could not remove $scratch_made" >&2
  die "unexpected scratch path: '$scratch' (from mktemp: $scratch_made)"
fi
sock="$scratch/rex.sock"
# A Unix socket path may have at most 103 bytes on macOS.
if [ "${#sock}" -ge 100 ]; then
  rmdir "$scratch" || echo "could not remove $scratch" >&2
  die "socket path too long (${#sock} bytes): $sock; set REX_BRIDGE_SCRATCH_ROOT to a shorter dir"
fi

real_state_existed=no
[ -e "$real_state" ] && real_state_existed=yes

server_pid=""
scratch_instance=""

# Stop the scratch server: SIGTERM to its exact PID, SIGKILL after 5 s. Its panes'
# processes end with it (checked at the end of the run).
stop_server() {
  if [ -n "$server_pid" ]; then
    # Only ever signal the exact PID we started, and only if it is still our server.
    if ps -p "$server_pid" -o command= 2>/dev/null | grep -qF -- "--listen unix://$sock"; then
      kill "$server_pid" 2>/dev/null
      local i=0
      while [ $i -lt 50 ] && ps -p "$server_pid" >/dev/null 2>&1; do
        sleep 0.1
        i=$((i + 1))
      done
      if ps -p "$server_pid" >/dev/null 2>&1; then
        echo "cleanup: scratch server $server_pid ignored SIGTERM, sending SIGKILL" >&2
        kill -9 "$server_pid" 2>/dev/null
      fi
    fi
  fi
  server_pid=""
}

cleanup() {
  stop_server
  if is_our_scratch "$scratch"; then
    rm -rf "$scratch"
  else
    echo "cleanup: not removing unexpected scratch path '$scratch'" >&2
  fi
  # Remove the root too if this run made it and nothing else is in it (another run
  # may be using it at the same time).
  if [ "$root_created" = yes ] && [ -z "$(ls -A "$root_real")" ]; then
    rmdir "$root_real" || echo "cleanup: could not remove $root_real" >&2
  fi
}
trap cleanup EXIT

passes=0
fails=0
pass() {
  echo "PASS $1"
  passes=$((passes + 1))
}
fail() {
  echo "FAIL $1"
  if [ -n "${2:-}" ]; then
    printf '%s\n' "$2" | sed 's/^/       /'
  fi
  fails=$((fails + 1))
}

# rex client against the scratch server only.
sx() {
  env -i HOME="$scratch/cli-home" PATH="$SAFE_PATH" \
    "$rex_bin" -S "unix://$sock" --autostart=false "$@"
}

# `rex config check --json FILE` with a given HOME. The snippet finds the module
# through REX_NVIM_BRIDGE_DIR (this checkout) unless the file pins another dir. Loads
# the file in the CLI process; it changes nothing.
config_check() {
  local home="$1" file="$2"
  env -i HOME="$home" PATH="$SAFE_PATH" REX_BRIDGE_STATE="$scratch/check-state" REX_NVIM_BRIDGE_DIR="$repo" \
    "$rex_bin" -S "unix://$sock" --autostart=false config check --json "$file"
}

now() {
  "$PERL" -MTime::HiRes=time -e 'printf "%.3f\n", time'
}

# jq -e on a JSON text; true when the filter yields true.
jq_true() {
  printf '%s' "$1" | "$JQ" -e "$2" >/dev/null 2>&1
}

module_version="$(sed -n 's/^M\.VERSION = "\(.*\)"$/\1/p' "$repo/rex/rex_bridge.lua")"
[ -n "$module_version" ] || die "cannot read M.VERSION from rex/rex_bridge.lua"

mkdir -p "$scratch/state" "$scratch/cli-home" "$scratch/check-state" \
  "$scratch/home" "$scratch/broken-repo/rex" "$scratch/server-state" || die "mkdir failed"

# A config = the snippet with its setup() options, and optionally its repo dir pinned.
# $1 = output file, $2 = repo dir to write into the snippet's `local repo =` line (""
# keeps that line, which reads REX_NVIM_BRIDGE_DIR = this checkout),
# $3 = text that replaces "()" in .setup().
write_config() {
  local out="$1" dir="$2" opts="$3"
  if [ -n "$dir" ]; then
    sed -e "s/\\.setup()/.setup($opts)/" \
      -e "s|^\\([[:space:]]*local repo = \\).*\$|\\1\"$dir\"|" "$repo/rex/snippet.lua" >"$out"
    grep -qF "local repo = \"$dir\"" "$out" || die "could not set the repo dir in $out"
  else
    sed "s/\\.setup()/.setup($opts)/" "$repo/rex/snippet.lua" >"$out"
  fi
  grep -qF ".setup($opts)" "$out" || die "could not set setup options in $out"
}

# A repo dir whose module has a syntax error at the end.
{
  cat "$repo/rex/rex_bridge.lua"
  echo 'local = this is a deliberate syntax error'
} >"$scratch/broken-repo/rex/rex_bridge.lua"

# The configs used below.
write_config "$scratch/init-test.lua" "" "{ test_actions = true }"
write_config "$scratch/init-keys.lua" "" "{ test_actions = true, key_probe = true }"
write_config "$scratch/init-panel-keys.lua" "" "{ keys = true }"
write_config "$scratch/draft-keys-and-probe.lua" "" "{ keys = true, key_probe = true }"
write_config "$scratch/init-broken.lua" "$scratch/broken-repo" ""
write_config "$scratch/draft-badopt.lua" "" "{ bogus = true }"
cp "$scratch/init-test.lua" "$scratch/init.lua"

# Panel stubs. Perl scripts, so the terminal's process reply names them through its
# `script` field (the leftover check reads script, argv0 and name). Each logs its name,
# PID, REX_BRIDGE_PANEL, DISABLE_AUTO_UPDATE and its args, then waits.
mkdir -p "$scratch/bin" || die "mkdir bin failed"
for prog in lazygit claude; do
  cat >"$scratch/bin/$prog" <<STUB || die "cannot write the $prog stub"
#!/usr/bin/perl
# Test stub for the $prog panel (scripts/test-rex.sh).
open(my \$fh, '>>', '$scratch/stub.log') or die "stub.log: \$!";
print \$fh join("\t", '$prog', \$\$, \$ENV{REX_BRIDGE_PANEL} // '', \$ENV{DISABLE_AUTO_UPDATE} // '', @ARGV), "\n";
close(\$fh);
sleep 3600;
STUB
  chmod +x "$scratch/bin/$prog" || die "chmod $prog failed"
done

# --- start the scratch server --------------------------------------------------------
# Gotcha: panes of a server started this way get no REX_SERVER, so `rex` inside a
# scratch pane (Lazygit's q command) would autostart yet another server under the
# scratch HOME (seen in practice). REX_SERVER in the server's env is inherited by
# its panes and points them at this scratch server.
env -i HOME="$scratch" PATH="$SAFE_PATH" REX_BRIDGE_STATE="$scratch/state" REX_SERVER="unix://$sock" \
  REX_NVIM_BRIDGE_DIR="$repo" \
  "$rex_bin" server run --listen "unix://$sock" --state-dir "$scratch/server-state" \
  --restore=false --no-fs --config "$scratch/init.lua" >"$scratch/server.log" 2>&1 &
server_pid=$! # env execs rex, so this is the server's own PID

ready=no
i=0
while [ $i -lt 100 ]; do
  if ! ps -p "$server_pid" >/dev/null 2>&1; then
    break
  fi
  if whoami_json="$(sx whoami --json 2>/dev/null)"; then
    ready=yes
    break
  fi
  sleep 0.1
  i=$((i + 1))
done
if [ "$ready" != yes ]; then
  cat "$scratch/server.log" >&2
  die "scratch server did not start"
fi
scratch_instance="$(printf '%s' "$whoami_json" | "$JQ" -r .instance_id)"
echo "scratch server pid $server_pid, instance $scratch_instance, dir $scratch"

if jq_true "$whoami_json" ".pid == $server_pid and .endpoint == \"unix://$sock\""; then
  pass "client reaches the scratch server (pid and socket match)"
else
  fail "client reaches the scratch server (pid and socket match)" "$whoami_json"
  die "not talking to the scratch server; stopping before any action runs"
fi

# Stop unless the server we reach is still the scratch server we started.
assert_scratch_server() {
  local who
  who="$(sx whoami --json 2>/dev/null)" || die "scratch server unreachable"
  jq_true "$who" ".pid == $server_pid and .instance_id == \"$scratch_instance\"" ||
    die "server identity changed: $who"
}

# Load another config: copy it over the --config path, check identity, reload.
reload_with() {
  local file="$1" out
  cp "$file" "$scratch/init.lua" || die "cp $file failed"
  assert_scratch_server
  out="$(sx config reload 2>&1)"
  reload_status=$?
  reload_output="$out"
}

# --- `rex config check` ------------------------------------------------------------
out="$(config_check "$scratch/home" "$repo/rex/snippet.lua" 2>"$scratch/err")"
status=$?
if [ $status -eq 0 ] && jq_true "$out" '(.diagnostics | length) == 0 and ([.actions[].name] | sort) == ["bridge_focus","bridge_panel","bridge_status"] and .bindings == 0'; then
  pass "config check: rex/snippet.lua loads the module with no warning (bridge_focus, bridge_panel, bridge_status; no test actions, no key binds)"
else
  fail "config check: rex/snippet.lua loads the module with no warning" "exit $status: $(cat "$scratch/err") $(printf '%s' "$out" | "$JQ" -c '{diagnostics, actions: [.actions[].name]}' 2>&1)"
fi

out="$(config_check "$scratch" "$scratch/init-broken.lua" 2>"$scratch/err")"
status=$?
if [ $status -eq 0 ] &&
  jq_true "$out" '(.diagnostics | length) == 1 and .diagnostics[0].severity == "warning" and (.diagnostics[0].message | contains("rex_bridge.load_error")) and ([.actions[].name]) == ["bridge_status"]'; then
  pass "config check: a broken module gives one non-fatal warning and the fallback bridge_status"
else
  fail "config check: a broken module gives one non-fatal warning and the fallback bridge_status" "exit $status: $(cat "$scratch/err") $(printf '%s' "$out" | "$JQ" -c '{diagnostics, actions: [.actions[].name]}' 2>&1)"
fi

# REX_NVIM_BRIDGE_DIR pointing at a dir without the module: the snippet's own message.
out="$(env -i HOME="$scratch/home" PATH="$SAFE_PATH" REX_BRIDGE_STATE="$scratch/check-state" \
  REX_NVIM_BRIDGE_DIR="$scratch/no-such-repo" \
  "$rex_bin" -S "unix://$sock" --autostart=false config check --json "$repo/rex/snippet.lua" 2>"$scratch/err")"
status=$?
if [ $status -eq 0 ] &&
  jq_true "$out" '(.diagnostics | length) == 1 and .diagnostics[0].severity == "warning" and (.diagnostics[0].message | contains("rex_bridge.load_error")) and ([.actions[].name]) == ["bridge_status"]'; then
  pass "config check: a repo dir without the module gives one non-fatal warning and the fallback bridge_status"
else
  fail "config check: a repo dir without the module" "exit $status: $(cat "$scratch/err") $(printf '%s' "$out" | "$JQ" -c '{diagnostics, actions: [.actions[].name]}' 2>&1)"
fi

out="$(config_check "$scratch" "$scratch/draft-badopt.lua" 2>"$scratch/err")"
status=$?
if [ $status -eq 0 ] && jq_true "$out" '(.diagnostics | length) == 1 and .diagnostics[0].severity == "warning" and ([.actions[].name]) == ["bridge_status"]'; then
  pass "config check: an unknown setup() option is caught by the snippet (warning, fallback bridge_status)"
else
  fail "config check: an unknown setup() option is caught by the snippet" "exit $status: $(printf '%s' "$out" | "$JQ" -c '{diagnostics, actions: [.actions[].name]}' 2>&1)"
fi

out="$(config_check "$scratch" "$scratch/draft-keys-and-probe.lua" 2>"$scratch/err")"
status=$?
if [ $status -eq 0 ] && jq_true "$out" '(.diagnostics | length) == 1 and (.diagnostics[0].message | contains("rex_bridge.load_error")) and ([.actions[].name]) == ["bridge_status"] and .bindings == 0'; then
  pass "config check: setup{ keys = true, key_probe = true } is refused (warning, fallback bridge_status, no binds)"
else
  fail "config check: keys + key_probe refused" "exit $status: $(printf '%s' "$out" | "$JQ" -c '{diagnostics, actions: [.actions[].name], bindings}' 2>&1)"
fi

# --- a session to run actions in (scratch server only) ------------------------------
new_json="$(sx new bridge-test --cwd "$scratch" --shell none --json -- /bin/sleep 3600)" || die "rex new failed on the scratch server"
block="$(printf '%s' "$new_json" | "$JQ" -r '.initial_windows[0].block_ids[0]')"
case "$block" in
  block:*) ;;
  *) die "no block id from rex new: $new_json" ;;
esac

act() {
  sx do -s "$block" -b "$block" "$@"
}

# --- phase 1: init-test.lua (test_actions) -------------------------------------------
out="$(act bridge_status 2>&1)"
status=$?
if [ $status -eq 0 ] && jq_true "$out" ".ok == true and .version == \"$module_version\" and .protocol == 1"; then
  pass "bridge_status -> ok, version $module_version, protocol 1"
else
  fail "bridge_status -> ok + version + protocol" "exit $status: $out"
fi

out="$(act bridge_probe 2>&1)"
status=$?
if [ $status -eq 0 ] && jq_true "$out" '.run_count == 1'; then
  pass "bridge_probe #1 -> run_count 1"
else
  fail "bridge_probe #1 -> run_count 1" "exit $status: $out"
fi
log_lines_1="$(grep -c 'INFO probe run=' "$scratch/state/rex.log" 2>/dev/null || true)"

out="$(act bridge_probe 2>&1)"
status=$?
probe2="$out"
if [ $status -eq 0 ] && jq_true "$out" '.run_count == 2'; then
  pass "bridge_probe #2 -> run_count 2 (module state persists between runs)"
else
  fail "bridge_probe #2 -> run_count 2" "exit $status: $out"
fi

if jq_true "$probe2" '.ok == true and .steps.probe_file.ok and .steps.git.ok and .steps.log.ok'; then
  pass "bridge_probe: every step ok"
else
  fail "bridge_probe: every step ok" "$(printf '%s' "$probe2" | "$JQ" -c .steps 2>&1)"
fi

if jq_true "$probe2" '.rex_sleep_type == "nil" and .lua_version == "Lua 5.1"'; then
  pass "bridge_probe: rex sleep is nil in config actions, _VERSION is Lua 5.1"
else
  fail "bridge_probe: rex sleep type nil, Lua 5.1" "$(printf '%s' "$probe2" | "$JQ" -c '{rex_sleep_type, lua_version}' 2>&1)"
fi

if jq_true "$probe2" ".ctx.origin == \"api\" and .ctx.block_id == \"$block\" and (.ctx.session_id | startswith(\"session:\")) and (.ctx.client_id | startswith(\"client:\"))"; then
  pass "bridge_probe: ctx from the CLI = {session_id, block_id = -b block, client_id, origin = api}"
else
  fail "bridge_probe: ctx from the CLI" "$(printf '%s' "$probe2" | "$JQ" -c .ctx 2>&1)"
fi

if jq_true "$probe2" ".state_dir == \"$scratch/state\"" &&
  [ -f "$scratch/state/probe.json" ] && [ ! -e "$scratch/state/probe.json.tmp" ] &&
  "$JQ" -e '.run == 2' "$scratch/state/probe.json" >/dev/null 2>&1; then
  pass "bridge_probe: probe.json written (tmp + rename) under the scratch STATE dir (REX_BRIDGE_STATE)"
else
  fail "bridge_probe: probe.json under the scratch STATE dir" "$(ls -la "$scratch/state" 2>&1)"
fi

if jq_true "$probe2" '.steps.git.output | test("^git version [0-9]")'; then
  pass "bridge_probe: /usr/bin/git --version via rex.exec -> $(printf '%s' "$probe2" | "$JQ" -r .steps.git.output)"
else
  fail "bridge_probe: git version string" "$(printf '%s' "$probe2" | "$JQ" -c .steps.git 2>&1)"
fi

log_lines_2="$(grep -c 'INFO probe run=' "$scratch/state/rex.log" 2>/dev/null || true)"
if [ "$log_lines_1" = 1 ] && [ "$log_lines_2" = 2 ] &&
  tail -n 1 "$scratch/state/rex.log" | grep -qE "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z INFO probe run=2 block_id=$block origin=api"; then
  pass "bridge_probe: one UTC line appended to STATE/rex.log per run"
else
  fail "bridge_probe: rex.log lines" "after run 1: $log_lines_1, after run 2: $log_lines_2; $(cat "$scratch/state/rex.log" 2>&1)"
fi

# Lock: two concurrent calls -> one created, one busy; a third later -> created.
act bridge_lock_test seconds=2 >"$scratch/lock1.out" 2>&1 &
lock1=$!
sleep 0.3
act bridge_lock_test seconds=2 >"$scratch/lock2.out" 2>&1 &
lock2=$!
sleep 0.2
# While the first call waits in rex.exec, other actions must still run at once
# (no pcall around the wait: Lua 5.1 cannot yield across pcall, so a wait inside it
# would block every other Lua action until it returns).
t0="$(now)"
status_during="$(act bridge_status 2>&1)"
status_during_rc=$?
t1="$(now)"
wait "$lock1"
rc1=$?
wait "$lock2"
rc2=$?
results="$(cat "$scratch/lock1.out" "$scratch/lock2.out" | "$JQ" -r .action 2>/dev/null | sort | tr '\n' ' ')"
if [ $rc1 -eq 0 ] && [ $rc2 -eq 0 ] && [ "$results" = "busy created " ]; then
  pass "bridge_lock_test: two concurrent calls -> exactly one created and one busy"
else
  fail "bridge_lock_test: two concurrent calls -> one created, one busy" "rc $rc1/$rc2: $(cat "$scratch/lock1.out" "$scratch/lock2.out")"
fi
elapsed="$("$PERL" -e "printf '%.2f', $t1 - $t0")"
if [ $status_during_rc -eq 0 ] && "$PERL" -e "exit(($t1 - $t0) < 1.0 ? 0 : 1)"; then
  pass "bridge_status answered in ${elapsed}s while bridge_lock_test waited in rex.exec"
else
  fail "bridge_status answered quickly during the lock test" "rc $status_during_rc, ${elapsed}s: $status_during"
fi
out="$(act bridge_lock_test seconds=0.2 2>&1)"
if jq_true "$out" '.action == "created"'; then
  pass "bridge_lock_test: a third call after both finished -> created"
else
  fail "bridge_lock_test: third call -> created" "$out"
fi

out="$(act bridge_key_probe key=cmd+l 2>&1)"
status=$?
keymap_json="$(sx keymap --json 2>&1)"
if [ $status -ne 0 ] && printf '%s' "$out" | grep -qF 'no action named "bridge_key_probe"' &&
  jq_true "$keymap_json" '(.bindings | length) == 0'; then
  pass "keys and key_probe off: no bridge_key_probe action, rex keymap lists no binds"
else
  fail "keys and key_probe off" "exit $status: $out; keymap: $keymap_json"
fi

# The fragments below refuse to run unless this is set (they need this script's
# scratch server and helpers).
test_rex_main=yes

# --- phase 1b: bridge_panel -----------------------------------------------------------
# shellcheck source=scripts/lib/rex-panels.inc.sh
. "$repo/scripts/lib/rex-panels.inc.sh"
panel_tests

# --- phase 1c: bridge_focus and Neovim against stub Claudes ------------------------
# shellcheck source=scripts/lib/rex-agents.inc.sh
. "$repo/scripts/lib/rex-agents.inc.sh"
agents_tests

# --- phase 1d: sending to a stub Claude from a headless Neovim ---------------------
# shellcheck source=scripts/lib/rex-send.inc.sh
. "$repo/scripts/lib/rex-send.inc.sh"
send_tests

# --- phase 2: reload with key_probe = true ----------------------------------------------
reload_with "$scratch/init-keys.lua"
if [ $reload_status -eq 0 ] && ! printf '%s' "$reload_output" | grep -qiE '^(warning|error)'; then
  pass "config reload (key_probe) on the scratch server, same instance, no warning"
else
  fail "config reload (key_probe)" "exit $reload_status: $reload_output"
fi

keymap_json="$(sx keymap --json 2>&1)"
want='[{"key":"cmd+i","action":"bridge_key_probe","arg":"cmd+i"},{"key":"cmd+l","action":"bridge_key_probe","arg":"cmd+l"},{"key":"cmd+u","action":"bridge_key_probe","arg":"cmd+u"},{"key":"shift+cmd+l","action":"bridge_key_probe","arg":"shift+cmd+l"}]'
got="$(printf '%s' "$keymap_json" | "$JQ" -c '[.bindings[] | {key: .keys[0], action, arg: .args.key}] | sort_by(.key)' 2>&1)"
if [ "$got" = "$want" ] && jq_true "$keymap_json" '(.diagnostics | length) == 0'; then
  pass "rex keymap lists cmd+l, cmd+u, cmd+i, shift+cmd+l as action binds to bridge_key_probe"
else
  fail "rex keymap lists the four key binds" "got $got; diagnostics: $(printf '%s' "$keymap_json" | "$JQ" -c .diagnostics 2>&1)"
fi

out="$(act bridge_key_probe key=cmd+l 2>&1)"
status=$?
if [ $status -eq 0 ] && jq_true "$out" '.key == "cmd+l" and .ok == true' &&
  tail -n 1 "$scratch/state/rex.log" | grep -qF "INFO key_probe key=cmd+l block_id=$block origin=api"; then
  pass "bridge_key_probe key=cmd+l via rex do -> logs key and ctx to rex.log"
else
  fail "bridge_key_probe via rex do" "exit $status: $out; last log line: $(tail -n 1 "$scratch/state/rex.log" 2>&1)"
fi

out="$(act bridge_probe 2>&1)"
if jq_true "$out" '.run_count == 1'; then
  pass "after reload the run counter starts again at 1 (fresh Lua state)"
else
  fail "after reload the run counter starts again at 1" "$out"
fi

# --- phase 2b: reload with keys = true (key binds are opt-in) ------------------------
panel_keys_tests

# Without test_actions (as in a user's init.lua) the test actions are not defined.
out="$(act bridge_probe 2>&1)"
out_lock="$(act bridge_lock_test 2>&1)"
if printf '%s' "$out" | grep -qF 'no action named "bridge_probe"' &&
  printf '%s' "$out_lock" | grep -qF 'no action named "bridge_lock_test"'; then
  pass "without test_actions: no bridge_probe and no bridge_lock_test"
else
  fail "without test_actions: the test actions must be missing" "$out; $out_lock"
fi

# --- phase 3: reload with a broken module ------------------------------------------------
reload_with "$scratch/init-broken.lua"
if [ $reload_status -eq 0 ] && printf '%s' "$reload_output" | grep -qE '^warning .*rex_bridge\.load_error'; then
  pass "config reload (broken module): non-fatal, one warning"
else
  fail "config reload (broken module): non-fatal, one warning" "exit $reload_status: $reload_output"
fi

out="$(act bridge_status 2>&1)"
status=$?
if [ $status -eq 1 ] && printf '%s' "$out" | grep -qF "Error: rex_bridge failed to load: "; then
  pass "bridge_status with a broken module -> exit 1, \"rex_bridge failed to load: ...\""
else
  fail "bridge_status with a broken module -> exit 1 + message" "exit $status: $out"
fi
printf '       %s\n' "$(printf '%s' "$out" | head -n 1 | cut -c1-160)"

out="$(act bridge_panel name=shell op=show 2>&1)"
if printf '%s' "$out" | grep -qF 'no action named "bridge_panel"'; then
  pass "broken module: none of its actions are defined (bridge_panel missing)"
else
  fail "broken module: bridge_panel should be missing" "$out"
fi

# --- nothing escaped the scratch dir --------------------------------------------------
if [ ! -e "$scratch/home/.local/state" ] && [ ! -e "$scratch/.local/state/rex-nvim-bridge" ] &&
  { [ "$real_state_existed" = yes ] || [ ! -e "$real_state" ]; }; then
  pass "no STATE dir outside \$REX_BRIDGE_STATE (real $real_state not created)"
else
  fail "no STATE dir outside \$REX_BRIDGE_STATE" "$(ls -la "$scratch/home/.local" "$scratch/.local" "$real_state" 2>&1)"
fi

assert_scratch_server

# --- nothing outlives the scratch server ---------------------------------------------
stop_server
left=""
# Signal only our own processes, by exact PID, and only while the PID still runs the
# exact program we started (a PID can be reused once the scratch server is gone):
# a stub's command line holds its full path under $scratch/bin/; the scratch Lazygit
# must match the command line recorded when it started, which names this repo's
# bridge.yml in --use-config-file.
for pid in $(cut -f2 "$scratch/stub.log" 2>/dev/null); do
  cmd="$(ps -p "$pid" -o command= 2>/dev/null)" || continue
  left="$left $pid($cmd)"
  case "$cmd" in
    *"$scratch/bin/"*) kill "$pid" 2>/dev/null ;;
  esac
done
if [ -n "${lazygit_pid:-}" ] && cmd="$(ps -p "$lazygit_pid" -o command= 2>/dev/null)"; then
  left="$left $lazygit_pid($cmd)"
  case "$cmd" in
    *"$repo/lazygit/bridge.yml"*)
      if [ "$cmd" = "${lazygit_cmd:-}" ]; then
        kill "$lazygit_pid" 2>/dev/null
      fi
      ;;
  esac
fi
strays="$(ps -axo pid=,command= | grep -F "rex server run" | grep -F "$scratch" | grep -v grep || true)"
stubs_seen="$(wc -l <"$scratch/stub.log" 2>/dev/null | tr -d ' ')"
if [ -z "$left" ] && [ -z "$strays" ] && [ "${stubs_seen:-0}" -gt 0 ]; then
  pass "no stub ($stubs_seen started), Lazygit or extra Rex server outlived the scratch server"
else
  fail "processes outlived the scratch server" "left:$left; stray servers: $strays; stubs started: $stubs_seen"
fi

echo
echo "test-rex: $passes passed, $fails failed"
[ $fails -eq 0 ]
