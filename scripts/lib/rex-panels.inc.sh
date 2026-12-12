# Sourced by scripts/test-rex.sh only, which sets test_rex_main=yes before it sources this.
if [ "${test_rex_main:-}" != yes ]; then echo "scripts/lib/rex-panels.inc.sh is part of scripts/test-rex.sh; run that script instead" >&2; return 2 2>/dev/null || exit 2; fi

# bridge_panel tests on the scratch server.
#
# Sourced by scripts/test-rex.sh, never run alone: it uses that script's scratch
# server and helpers (sx, pass, fail, jq_true, reload_with, die, $scratch, $repo, $JQ).
# Every session here is a new session on the scratch server, so tests do not see each
# other's panels. Panel programs are the Perl stubs in $scratch/bin (bin_dir arg).
# shellcheck shell=bash

# --- helpers -------------------------------------------------------------------------

# A new session whose tiled block runs /bin/sleep in dir $2 (default $scratch);
# prints that block's id.
new_session() {
  local json id
  json="$(sx new "$1" --cwd "${2:-$scratch}" --shell none --json -- /bin/sleep 3600)" || die "rex new $1 failed"
  id="$(printf '%s' "$json" | "$JQ" -r '.initial_windows[0].block_ids[0]')"
  case "$id" in
    block:*) printf '%s' "$id" ;;
    *) die "no block id from rex new $1: $json" ;;
  esac
}

# bridge_panel run on block $1 (as -s and -b), with the remaining k=v args.
panel() {
  local b="$1"
  shift
  sx do --json -s "$b" -b "$b" bridge_panel "$@"
}

# The session id of block $1.
session_of() {
  sx api call -s "$1" session.view | "$JQ" -r .session_id
}

# Focus block $2 (in block $1's session) through the API.
focus_on() {
  sx api call -s "$1" session.focus_block "{\"session_id\":\"$(session_of "$1")\",\"block_id\":\"$2\"}" >/dev/null ||
    die "focus_block $2 failed"
}

# The first window of block $1's session: focused block and its layers.
window_of() {
  sx api call -s "$1" session.view | "$JQ" -c '.windows[0] | {focused: .focused_block_id, layers: [.layers[] | {layer_id, kind, state, bounds, labels: [.blocks[].label], blocks: [.blocks[].block_id]}]}'
}

# How many layers of block $1's window hold a block labelled $2.
count_label() {
  window_of "$1" | "$JQ" --arg l "$2" '[.layers[] | select(.labels | index($l))] | length'
}

# The layer of block $1's window holding label $2, as JSON (or null).
layer_with() {
  window_of "$1" | "$JQ" -c --arg l "$2" '[.layers[] | select(.labels | index($l))][0]'
}

# The terminal process reply of block $2 (in block $1's session).
process_of() {
  sx api call -s "$1" block.method "{\"block_id\":\"$2\",\"method\":\"process\",\"args\":{}}"
}

# True when block $2's foreground goes by name $3 (script, argv0 or name).
fg_is() {
  process_of "$1" "$2" 2>/dev/null | "$JQ" -e --arg n "$3" \
    '.foreground as $f | [($f.script // empty), ($f.argv0 // empty), ($f.name // empty)] | map(sub("^.*/"; "") | sub("^-"; "")) | index($n) != null' >/dev/null 2>&1
}

# poll TRIES CMD...: run CMD every 0.1 s until it succeeds, at most TRIES times.
poll() {
  local tries="$1" i=0
  shift
  while [ $i -lt "$tries" ]; do
    if "$@"; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# The stub.log line of the newest start of program $1.
stub_line() {
  grep "^$1	" "$scratch/stub.log" 2>/dev/null | tail -n 1
}

has_stub_line() {
  [ -n "$(stub_line "$1")" ]
}

# True when block $1's screen shows text $2.
screen_has() {
  sx capture -b "$1" 2>/dev/null | grep -qF "$2"
}

# True when the layer holding label $2 (block $1's window) has state $3.
label_state_is() {
  [ "$(layer_with "$1" "$2" | "$JQ" -r .state)" = "$3" ]
}

label_count_is() {
  [ "$(count_label "$1" "$2")" = "$3" ]
}

pid_gone() {
  ! ps -p "$1" >/dev/null 2>&1
}

stub_count() {
  grep -c "^$1	" "$scratch/stub.log" 2>/dev/null || true
}

# --- the tests -------------------------------------------------------------------------

panel_cycle_test() {
  local b out1 out2 out3 lb win want_cwd line
  b="$(new_session panel-cycle)"
  rm -f "$scratch/state/rex-state.json"
  want_cwd="$(/usr/bin/git -C "$scratch" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$scratch")"

  out1="$(panel "$b" name=lazygit op=toggle bin_dir="$scratch/bin" 2>&1)"
  lb="$(printf '%s' "$out1" | "$JQ" -r .block_id 2>/dev/null)"
  win="$(window_of "$b")"
  if jq_true "$out1" ".action == \"created\" and .mode == \"float\" and .cwd == \"$want_cwd\"" &&
    jq_true "$win" "(.layers | length) == 2 and .layers[1].labels == [\"lazygit\"] and .layers[1].bounds == [0.075,0.06,0.85,0.88] and .focused == \"$lb\""; then
    pass "toggle on a missing lazygit panel: created, float bounds, focused, cwd = $want_cwd (git toplevel of the block's cwd \$scratch)"
  else
    fail "toggle on a missing panel -> created" "$out1; $win"
  fi

  poll 50 has_stub_line lazygit
  line="$(stub_line lazygit)"
  if [ "$(printf '%s' "$line" | cut -f3)" = lazygit ] &&
    [ "$(printf '%s' "$line" | cut -f5-)" = "--use-config-file	$repo/lazygit/bridge.yml" ] &&
    poll 50 fg_is "$b" "$lb" lazygit; then
    pass "Lazygit runs with --use-config-file <repo>/lazygit/bridge.yml (no user config.yml) and REX_BRIDGE_PANEL=lazygit"
  else
    fail "Lazygit command and env" "stub.log: $line"
  fi

  out2="$(panel "$b" name=lazygit op=toggle 2>&1)"
  win="$(window_of "$b")"
  if jq_true "$out2" '.action == "hidden" and .state == "focused"' &&
    jq_true "$win" ".layers[1].state == \"minimized\" and .focused == \"$b\""; then
    pass "toggle on the focused panel: minimized, focus back on the block before"
  else
    fail "toggle on the focused panel -> hidden" "$out2; $win"
  fi

  out3="$(panel "$b" name=lazygit op=toggle 2>&1)"
  win="$(window_of "$b")"
  if jq_true "$out3" ".action == \"shown\" and .state == \"minimized\" and .block_id == \"$lb\"" &&
    jq_true "$win" ".layers[1].state == null and .focused == \"$lb\" and (.layers | length) == 2" &&
    [ "$(stub_count lazygit)" = 1 ]; then
    pass "toggle on the minimized panel: shown and focused, same layer and same Lazygit process"
  else
    fail "toggle on the minimized panel -> shown" "$out3; $win; stubs: $(stub_count lazygit)"
  fi

  out1="$(panel "$b" name=lazygit op=hide 2>&1)"
  out2="$(panel "$b" name=lazygit op=hide 2>&1)"
  if jq_true "$out1" '.action == "hidden"' && jq_true "$out2" '.action == "nothing" and .state == "minimized"'; then
    pass "hide: focused -> hidden; minimized -> nothing"
  else
    fail "hide on focused and minimized" "$out1; $out2"
  fi
}

# The rest of the toggle/show/hide/ensure/flip table on a server (the stub spec in
# tests/rex_module_spec.lua covers every cell too).
panel_table_test() {
  local b d out win cl
  b="$(new_session panel-table)"
  out="$(panel "$b" name=lazygit op=hide 2>&1)"
  if jq_true "$out" '.action == "nothing" and .state == "missing" and .mode == "float"' && [ "$(count_label "$b" lazygit)" = 0 ]; then
    pass "hide on a missing panel: nothing, nothing created"
  else
    fail "hide on a missing panel" "$out"
  fi

  d="$(panel "$b" name=shell op=toggle 2>&1 | "$JQ" -r .block_id)"
  out="$(panel "$b" name=shell op=show 2>&1)"
  if jq_true "$out" ".action == \"focused\" and .state == \"focused\" and .block_id == \"$d\""; then
    pass "show on a focused panel: focused (raise), same block"
  else
    fail "show on a focused panel" "$out"
  fi

  focus_on "$b" "$b"
  out="$(panel "$b" name=shell op=toggle 2>&1)"
  win="$(window_of "$b")"
  if jq_true "$out" '.action == "focused" and .state == "visible"' && jq_true "$win" ".focused == \"$d\" and .layers[1].state == null"; then
    pass "toggle on a visible, unfocused panel: focused (raise), not minimized"
  else
    fail "toggle on a visible, unfocused panel" "$out; $win"
  fi

  focus_on "$b" "$b"
  out="$(panel "$b" name=shell op=show 2>&1)"
  if jq_true "$out" '.action == "focused" and .state == "visible"' && jq_true "$(window_of "$b")" ".focused == \"$d\""; then
    pass "show on a visible, unfocused panel: focused (raise)"
  else
    fail "show on a visible, unfocused panel" "$out"
  fi

  focus_on "$b" "$b"
  out="$(panel "$b" name=shell op=hide 2>&1)"
  win="$(window_of "$b")"
  if jq_true "$out" '.action == "hidden" and .state == "visible"' && jq_true "$win" ".focused == \"$b\" and .layers[1].state == \"minimized\""; then
    pass "hide on a visible, unfocused panel: hidden (minimized), focus stays"
  else
    fail "hide on a visible, unfocused panel" "$out; $win"
  fi

  # ensure twice in a row (no race): created, then exists; hidden: still exists.
  out="$(panel "$b" name=claude op=ensure bin_dir="$scratch/bin" 2>&1)"
  cl="$(printf '%s' "$out" | "$JQ" -r .block_id 2>/dev/null)"
  out="$(panel "$b" name=claude op=ensure bin_dir="$scratch/bin" 2>&1)"
  if jq_true "$out" ".action == \"exists\" and .block_id == \"$cl\"" && [ "$(count_label "$b" claude)" = 1 ]; then
    pass "ensure on a found claude panel: exists, nothing created"
  else
    fail "ensure on a found panel -> exists" "$out"
  fi
  panel "$b" name=claude op=hide >/dev/null 2>&1
  out="$(panel "$b" name=claude op=ensure bin_dir="$scratch/bin" 2>&1)"
  if jq_true "$out" '.action == "exists" and .state == "minimized"' && label_state_is "$b" claude minimized; then
    pass "ensure on a minimized claude panel: exists, stays minimized"
  else
    fail "ensure on a minimized panel" "$out; $(window_of "$b")"
  fi
}

panel_flip_missing_test() {
  local b out win
  b="$(new_session panel-flip-missing)"
  rm -f "$scratch/state/rex-state.json"
  out="$(panel "$b" name=lazygit op=flip bin_dir="$scratch/bin" 2>&1)"
  win="$(window_of "$b")"
  if jq_true "$out" '.action == "flipped" and .created == true and .mode == "side"' &&
    "$JQ" -e '.lazygit_mode == "side"' "$scratch/state/rex-state.json" >/dev/null 2>&1 &&
    jq_true "$(layer_with "$b" lazygit)" '.bounds == [0.55,0,0.45,1]'; then
    pass "flip on a missing panel: created in the new mode (side saved, side bounds)"
  else
    fail "flip on a missing panel" "$out; $win; state: $(cat "$scratch/state/rex-state.json" 2>&1)"
  fi

  # The saved mode (float or side) is read on create.
  b="$(new_session panel-saved-side)"
  printf '{"lazygit_mode":"side"}' >"$scratch/state/rex-state.json"
  out="$(panel "$b" name=lazygit op=toggle bin_dir="$scratch/bin" 2>&1)"
  if jq_true "$out" '.action == "created" and .mode == "side"' && jq_true "$(layer_with "$b" lazygit)" '.bounds == [0.55,0,0.45,1]'; then
    pass "toggle with a saved lazygit_mode of side: created with side bounds"
  else
    fail "create in the saved side mode" "$out; $(layer_with "$b" lazygit)"
  fi
  rm -f "$scratch/state/rex-state.json"
}

# The user's config.yml exists (as on the real machine): the --use-config-file value is
# "<HOME>/Library/Application Support/lazygit/config.yml,<repo>/lazygit/bridge.yml",
# one argv word although it has a space.
panel_user_config_test() {
  local b cfgdir cfg out lb line before
  cfgdir="$scratch/Library/Application Support/lazygit"
  cfg="$cfgdir/config.yml"
  mkdir -p "$cfgdir" || die "mkdir $cfgdir failed"
  printf 'gui:\n  nerdFontsVersion: ""\n' >"$cfg" || die "cannot write $cfg"
  before="$(stub_count lazygit)"
  b="$(new_session panel-user-config)"
  out="$(panel "$b" name=lazygit op=show bin_dir="$scratch/bin" 2>&1)"
  lb="$(printf '%s' "$out" | "$JQ" -r .block_id 2>/dev/null)"
  poll 50 stub_count_above lazygit "$before"
  line="$(stub_line lazygit)"
  # Fields are tab-separated, so this equality also proves exactly two args.
  if jq_true "$out" '.action == "created"' &&
    [ "$(printf '%s' "$line" | cut -f5-)" = "--use-config-file	$cfg,$repo/lazygit/bridge.yml" ] &&
    poll 50 fg_is "$b" "$lb" lazygit; then
    pass "with a user config.yml: Lazygit gets '--use-config-file' and '<config.yml path with a space>,<repo>/lazygit/bridge.yml' as two whole args"
  else
    fail "Lazygit command with a user config.yml" "$out; stub.log: $line"
  fi
  rm -f "$cfg"
}

stub_count_above() {
  [ "$(stub_count "$1")" -gt "$2" ]
}

# Create cwd: the focused block's cwd raised to its git toplevel.
panel_git_root_test() {
  local repo_dir deep b out
  repo_dir="$scratch/gitrepo"
  deep="$repo_dir/sub/deep"
  mkdir -p "$deep" || die "mkdir $deep failed"
  /usr/bin/git -C "$repo_dir" init -q || die "git init $repo_dir failed"
  b="$(new_session panel-git-root "$deep")"
  out="$(panel "$b" name=shell op=toggle 2>&1)"
  if jq_true "$out" ".action == \"created\" and .cwd == \"$repo_dir\""; then
    pass "create cwd: a block in <repo>/sub/deep gives cwd = the git toplevel <repo>"
  else
    fail "create cwd = git toplevel" "$out (want $repo_dir)"
  fi
  out="$(panel "$b" name=claude op=ensure cwd="$deep" bin_dir="$scratch/bin" 2>&1)"
  if jq_true "$out" ".action == \"created\" and .cwd == \"$repo_dir\""; then
    pass "create cwd: an explicit cwd in <repo>/sub/deep is raised to the git toplevel too"
  else
    fail "explicit cwd raised to the git toplevel" "$out (want $repo_dir)"
  fi
  # /usr is in no git work tree: the explicit cwd is used as is.
  out="$(panel "$b" name=lazygit op=ensure cwd=/usr bin_dir="$scratch/bin" 2>&1)"
  if jq_true "$out" '.action == "created" and .cwd == "/usr"'; then
    pass "create cwd: an explicit cwd outside any git work tree (/usr) is used as is"
  else
    fail "explicit cwd outside a work tree" "$out"
  fi
}

panel_lock_test() {
  local b p1 p2 rc1 rc2 results n
  b="$(new_session panel-race)"
  # test_delay holds the lock 1 s inside the create, so the two calls overlap.
  panel "$b" name=shell op=toggle test_delay=1 >"$scratch/race1.out" 2>&1 &
  p1=$!
  panel "$b" name=shell op=toggle test_delay=1 >"$scratch/race2.out" 2>&1 &
  p2=$!
  wait "$p1"
  rc1=$?
  wait "$p2"
  rc2=$?
  results="$(cat "$scratch/race1.out" "$scratch/race2.out" | "$JQ" -r .action 2>/dev/null | sort | tr '\n' ' ')"
  n="$(count_label "$b" "shell drawer")"
  if [ $rc1 -eq 0 ] && [ $rc2 -eq 0 ] && [ "$results" = "busy created " ] && [ "$n" = 1 ]; then
    pass "two concurrent creates: one created, one busy, one shell drawer layer"
  else
    fail "two concurrent creates -> one layer" "rc $rc1/$rc2, results '$results', layers $n: $(cat "$scratch/race1.out" "$scratch/race2.out")"
  fi

  # No delay: whatever the timing, Start Claude (ensure) twice makes one Claude panel.
  panel "$b" name=claude op=ensure bin_dir="$scratch/bin" >"$scratch/race3.out" 2>&1 &
  p1=$!
  panel "$b" name=claude op=ensure bin_dir="$scratch/bin" >"$scratch/race4.out" 2>&1 &
  p2=$!
  wait "$p1"
  rc1=$?
  wait "$p2"
  rc2=$?
  results="$(cat "$scratch/race3.out" "$scratch/race4.out" | "$JQ" -r .action 2>/dev/null | sort | tr '\n' ' ')"
  n="$(count_label "$b" claude)"
  case "$results" in
    "busy created " | "created exists ") ok_results=yes ;;
    *) ok_results=no ;;
  esac
  if [ $rc1 -eq 0 ] && [ $rc2 -eq 0 ] && [ "$ok_results" = yes ] && [ "$n" = 1 ]; then
    pass "two concurrent ensure calls (no delay): one claude layer ($results)"
  else
    fail "two concurrent ensure calls -> one claude layer" "rc $rc1/$rc2, results '$results', layers $n"
  fi
  poll 50 has_stub_line claude
  # Fields: name, pid, REX_BRIDGE_PANEL, DISABLE_AUTO_UPDATE, then the args (none).
  if [ "$(stub_line claude | cut -f3-)" = "claude	true" ]; then
    pass "Claude panel env: REX_BRIDGE_PANEL=claude, DISABLE_AUTO_UPDATE=true, no args"
  else
    fail "Claude panel env" "stub.log: $(stub_line claude)"
  fi
}

panel_empty_tiled_test() {
  local b sid out status db
  b="$(new_session panel-empty)"
  out="$(panel "$b" name=shell op=show 2>&1)"
  db="$(printf '%s' "$out" | "$JQ" -r .block_id 2>/dev/null)"
  sid="$(sx api call -s "$b" session.view | "$JQ" -r .session_id)"
  sx api call block.close "{\"session_id\":\"$sid\",\"block_id\":\"$b\"}" >/dev/null || die "block.close failed"
  out="$(panel "$db" name=shell op=hide 2>&1)"
  status=$?
  if [ $status -eq 1 ] && printf '%s' "$out" | grep -qF "Error: Nothing behind this panel. Open Neovim or a shell first." &&
    grep -qF "ERROR bridge_panel: Nothing behind this panel." "$scratch/state/rex.log"; then
    pass "hide with an empty tiled layer -> exit 1, \"Nothing behind this panel. Open Neovim or a shell first.\" (logged)"
  else
    fail "hide with an empty tiled layer gives the message" "exit $status: $out"
  fi
}

panel_flip_test() {
  local b out win lb
  b="$(new_session panel-flip)"
  rm -f "$scratch/state/rex-state.json"
  out="$(panel "$b" name=lazygit op=toggle bin_dir="$scratch/bin" 2>&1)"
  lb="$(printf '%s' "$out" | "$JQ" -r .block_id 2>/dev/null)"
  out="$(panel "$b" name=lazygit op=flip 2>&1)"
  win="$(window_of "$b")"
  if jq_true "$out" '.action == "flipped" and .mode == "side"' &&
    "$JQ" -e '.lazygit_mode == "side"' "$scratch/state/rex-state.json" >/dev/null 2>&1 &&
    [ ! -e "$scratch/state/rex-state.json.tmp" ] &&
    jq_true "$win" ".layers[1].bounds == [0.55,0,0.45,1] and .layers[1].blocks == [\"$lb\"]"; then
    pass "flip: mode side saved to STATE/rex-state.json (atomic), panel resized to [0.55,0,0.45,1]"
  else
    fail "flip saves the mode and resizes" "$out; $win; state: $(cat "$scratch/state/rex-state.json" 2>&1)"
  fi

  panel "$b" name=lazygit op=hide >/dev/null 2>&1
  out="$(panel "$b" name=lazygit op=flip 2>&1)"
  win="$(window_of "$b")"
  if jq_true "$out" '.action == "flipped" and .mode == "float" and .state == "minimized"' &&
    jq_true "$win" ".layers[1].bounds == [0.075,0.06,0.85,0.88] and .layers[1].state == null and .focused == \"$lb\"" &&
    "$JQ" -e '.lazygit_mode == "float"' "$scratch/state/rex-state.json" >/dev/null 2>&1; then
    pass "flip on a minimized panel: float saved, resized, shown and focused"
  else
    fail "flip on a minimized panel" "$out; $win"
  fi

  # Show never resizes: a panel the user moved stays where it is.
  sx api call -s "$b" session.resize_layer "{\"session_id\":\"$(sx api call -s "$b" session.view | "$JQ" -r .session_id)\",\"layer_id\":\"$(layer_with "$b" lazygit | "$JQ" -r .layer_id)\",\"bounds\":[0.2,0.2,0.5,0.5]}" >/dev/null
  panel "$b" name=lazygit op=hide >/dev/null 2>&1
  out="$(panel "$b" name=lazygit op=show 2>&1)"
  if jq_true "$out" '.action == "shown"' && jq_true "$(layer_with "$b" lazygit)" '.bounds == [0.2,0.2,0.5,0.5]'; then
    pass "show keeps a moved panel's bounds (bounds only on create and flip)"
  else
    fail "show keeps bounds" "$out; $(layer_with "$b" lazygit)"
  fi
}

panel_docked_test() {
  local b dock out win n
  b="$(new_session panel-dock)"
  dock="$(sx split -b "$b" --label "shell drawer" --focus=false --json -- /bin/sleep 3600 | "$JQ" -r '.block_id // .block_ids[0] // empty')"
  [ -n "$dock" ] || die "rex split did not return a block id"
  out="$(panel "$b" name=shell op=show 2>&1)"
  win="$(window_of "$b")"
  n="$(printf '%s' "$win" | "$JQ" '.layers | length')"
  if jq_true "$out" ".action == \"focused\" and .state == \"docked\" and .block_id == \"$dock\"" && [ "$n" = 1 ] &&
    jq_true "$win" ".focused == \"$dock\""; then
    pass "a docked (tiled) shell drawer is found and focused, not duplicated"
  else
    fail "docked panel found, not duplicated" "$out; $win"
  fi
  out="$(panel "$b" name=shell op=toggle 2>&1)"
  if jq_true "$out" '.action == "nothing" and .state == "docked_focused"' && [ "$(window_of "$b" | "$JQ" '.layers | length')" = 1 ]; then
    pass "toggle on a focused docked panel: nothing (going back to Neovim is not available yet), still one layer"
  else
    fail "toggle on a focused docked panel" "$out"
  fi
  focus_on "$b" "$b"
  out="$(panel "$b" name=shell op=toggle 2>&1)"
  if jq_true "$out" ".action == \"focused\" and .state == \"docked\" and .block_id == \"$dock\"" &&
    jq_true "$(window_of "$b")" ".focused == \"$dock\" and (.layers | length) == 1"; then
    pass "toggle on an unfocused docked panel: focused (focus_block), still one layer"
  else
    fail "toggle on an unfocused docked panel" "$out"
  fi

  # A docked Lazygit: flip and hide change nothing, and flip keeps the saved mode.
  b="$(new_session panel-dock-lazygit)"
  dock="$(sx split -b "$b" --label lazygit --focus=false --json -- /bin/sleep 3600 | "$JQ" -r '.block_id // .block_ids[0] // empty')"
  [ -n "$dock" ] || die "rex split --label lazygit did not return a block id"
  printf '{"lazygit_mode":"float"}' >"$scratch/state/rex-state.json"
  out="$(panel "$b" name=lazygit op=flip 2>&1)"
  if jq_true "$out" '.action == "nothing" and .state == "docked"' &&
    "$JQ" -e '.lazygit_mode == "float"' "$scratch/state/rex-state.json" >/dev/null 2>&1 &&
    [ "$(window_of "$b" | "$JQ" '.layers | length')" = 1 ]; then
    pass "flip on a docked lazygit panel: nothing, saved mode unchanged (float)"
  else
    fail "flip on a docked panel" "$out; state: $(cat "$scratch/state/rex-state.json" 2>&1)"
  fi
  out="$(panel "$b" name=lazygit op=hide 2>&1)"
  if jq_true "$out" '.action == "nothing" and .state == "docked"' && [ "$(window_of "$b" | "$JQ" '.layers | length')" = 1 ]; then
    pass "hide on a docked lazygit panel: nothing"
  else
    fail "hide on a docked panel" "$out"
  fi
  rm -f "$scratch/state/rex-state.json"
}

# A floating layer labelled $2 made directly through the API (not by bridge_panel), in
# block $1's session, running command JSON $3 ("null" = the login shell). Prints its
# block id.
api_float() {
  local sid opts
  sid="$(sx api call -s "$1" session.view | "$JQ" -r .session_id)"
  opts="{\"cwd\":\"$scratch\"}"
  if [ "$3" != null ]; then
    opts="{\"cwd\":\"$scratch\",\"command\":$3}"
  fi
  sx api call -s "$1" session.new_layer \
    "{\"session_id\":\"$sid\",\"bounds\":[0.1,0.1,0.5,0.5],\"focus\":false,\"layout\":{\"block\":{\"flavor\":\"com.superlogical.terminal.shell\",\"label\":\"$2\",\"options\":$opts}}}" |
    "$JQ" -r '.block_ids[0]'
}

panel_leftover_test() {
  local b old old_layer out new_layer win
  b="$(new_session panel-leftover)"
  old="$(api_float "$b" lazygit null)"
  old_layer="$(layer_with "$b" lazygit | "$JQ" -r .layer_id)"
  if ! poll 50 fg_is "$b" "$old" zsh; then
    fail "leftover setup: the lazygit-labelled shell never showed zsh" "$(process_of "$b" "$old" 2>&1)"
    return
  fi
  out="$(panel "$b" name=lazygit op=show bin_dir="$scratch/bin" 2>&1)"
  new_layer="$(layer_with "$b" lazygit | "$JQ" -r .layer_id)"
  win="$(window_of "$b")"
  if jq_true "$out" '.action == "created" and .replaced == true' && [ "$(count_label "$b" lazygit)" = 1 ] &&
    [ -n "$new_layer" ] && [ "$new_layer" != "$old_layer" ] &&
    poll 50 fg_is "$b" "$(printf '%s' "$out" | "$JQ" -r .block_id)" lazygit; then
    pass "a lazygit-labelled panel showing a plain shell is closed and replaced by Lazygit"
  else
    fail "lazygit-labelled shell replaced" "$out; $win"
  fi

  # A Lazygit panel this load did not create (as after a reload) is kept.
  b="$(new_session panel-keep)"
  old="$(api_float "$b" lazygit "[\"$scratch/bin/lazygit\"]")"
  old_layer="$(layer_with "$b" lazygit | "$JQ" -r .layer_id)"
  if ! poll 50 fg_is "$b" "$old" lazygit; then
    fail "keep setup: the stub never ran" "$(process_of "$b" "$old" 2>&1)"
    return
  fi
  out="$(panel "$b" name=lazygit op=show 2>&1)"
  if jq_true "$out" ".action == \"focused\" and .block_id == \"$old\" and .replaced == null" &&
    [ "$(count_label "$b" lazygit)" = 1 ]; then
    pass "a found panel running Lazygit is kept (foreground checked, not replaced)"
  else
    fail "a running Lazygit is kept" "$out"
  fi

  # Claude: op=ensure replaces a claude-labelled plain shell, without taking focus.
  b="$(new_session panel-claude)"
  old="$(api_float "$b" claude null)"
  if ! poll 50 fg_is "$b" "$old" zsh; then
    fail "claude leftover setup: no zsh" "$(process_of "$b" "$old" 2>&1)"
    return
  fi
  out="$(panel "$b" name=claude op=ensure bin_dir="$scratch/bin" 2>&1)"
  win="$(window_of "$b")"
  if jq_true "$out" '.action == "created" and .replaced == true' && [ "$(count_label "$b" claude)" = 1 ] &&
    jq_true "$win" ".focused == \"$b\""; then
    pass "ensure replaces a claude-labelled plain shell, and does not take focus"
  else
    fail "claude ensure replaces a plain shell" "$out; $win"
  fi
}

# A floating layer split in two, made through the API: block "lazygit" (the login
# shell, a leftover) and block "my work" running /bin/sleep. Prints the layer JSON.
api_split_float() {
  local sid opts_shell opts_sleep
  sid="$(session_of "$1")"
  opts_shell="{\"cwd\":\"$scratch\"}"
  opts_sleep="{\"cwd\":\"$scratch\",\"command\":[\"/bin/sleep\",\"3600\"]}"
  sx api call -s "$1" session.new_layer \
    "{\"session_id\":\"$sid\",\"bounds\":[0.1,0.1,0.6,0.6],\"focus\":false,\"layout\":{\"split\":{\"direction\":\"horizontal\",\"before\":{\"block\":{\"flavor\":\"com.superlogical.terminal.shell\",\"label\":\"lazygit\",\"options\":$opts_shell}},\"after\":{\"block\":{\"flavor\":\"com.superlogical.terminal.shell\",\"label\":\"my work\",\"options\":$opts_sleep}}}}}"
}

# Safety: close_layer ends every block of the layer, so a leftover
# that shares its float with other panes is never closed.
panel_shared_leftover_test() {
  local b made layer lg work work_pid out after
  b="$(new_session panel-shared)"
  made="$(api_split_float "$b")" || die "split float failed"
  layer="$(printf '%s' "$made" | "$JQ" -r .layer_id)"
  lg="$(printf '%s' "$made" | "$JQ" -r '.block_ids[0]')"
  work="$(printf '%s' "$made" | "$JQ" -r '.block_ids[1]')"
  if ! poll 50 fg_is "$b" "$lg" zsh || ! poll 50 fg_is "$b" "$work" sleep; then
    fail "shared leftover setup" "$made; $(process_of "$b" "$lg" 2>&1); $(process_of "$b" "$work" 2>&1)"
    return
  fi
  work_pid="$(process_of "$b" "$work" | "$JQ" -r .foreground.pid)"
  out="$(panel "$b" name=lazygit op=show bin_dir="$scratch/bin" 2>&1)"
  after="$(layer_with "$b" lazygit)"
  if jq_true "$out" ".action == \"focused\" and .layer_id == \"$layer\" and .replaced == null and (.reason | contains(\"not replaced\"))" &&
    jq_true "$after" ".layer_id == \"$layer\" and .blocks == [\"$lg\", \"$work\"]" &&
    [ "$(count_label "$b" lazygit)" = 1 ] && ps -p "$work_pid" >/dev/null 2>&1 &&
    grep -qF "WARN bridge_panel: the lazygit panel does not run lazygit, but its layer holds 1 other pane(s)" "$scratch/state/rex.log"; then
    pass "a lazygit leftover sharing its float with another pane is NOT closed: same layer, the other pane's program runs, reason logged"
  else
    fail "shared leftover kept" "$out; $after; work pid $work_pid alive: $(ps -p "$work_pid" -o pid= 2>&1)"
  fi
  out="$(panel "$b" name=lazygit op=flip 2>&1)"
  if jq_true "$out" '.action == "flipped" and (.reason | contains("not replaced"))' && ps -p "$work_pid" >/dev/null 2>&1 &&
    [ "$(count_label "$b" lazygit)" = 1 ]; then
    pass "flip on the shared leftover resizes it, closes nothing"
  else
    fail "flip on a shared leftover" "$out"
  fi
  rm -f "$scratch/state/rex-state.json"
}

# Replacing a focused leftover must not bring back a minimized float: the new panel is
# made first (with focus), then the leftover is closed (Rex hands focus back along the
# focus history when the focused float closes).
panel_replace_focus_test() {
  local b old cl out win
  b="$(new_session panel-replace-focus)"
  old="$(api_float "$b" lazygit null)"
  if ! poll 50 fg_is "$b" "$old" zsh; then
    fail "replace-focus setup: no zsh" "$(process_of "$b" "$old" 2>&1)"
    return
  fi
  cl="$(panel "$b" name=claude op=toggle bin_dir="$scratch/bin" 2>&1 | "$JQ" -r .block_id)"
  focus_on "$b" "$old"
  panel "$b" name=claude op=hide >/dev/null 2>&1
  win="$(window_of "$b")"
  if ! jq_true "$win" ".focused == \"$old\"" || ! label_state_is "$b" claude minimized; then
    fail "replace-focus setup: want the leftover focused and claude minimized" "$win"
    return
  fi
  out="$(panel "$b" name=lazygit op=show bin_dir="$scratch/bin" 2>&1)"
  win="$(window_of "$b")"
  if jq_true "$out" '.action == "created" and .replaced == true' &&
    jq_true "$win" ".focused == \"$(printf '%s' "$out" | "$JQ" -r .block_id)\"" &&
    label_state_is "$b" claude minimized && [ "$(count_label "$b" lazygit)" = 1 ]; then
    pass "replacing a focused leftover: new Lazygit focused, the minimized claude panel stays minimized"
  else
    fail "replacing a focused leftover keeps other floats minimized" "$out; $win (claude $cl)"
  fi
}

panel_args_test() {
  local b out status
  b="$(new_session panel-args)"
  out="$(panel "$b" name=claude op=flip 2>&1)"
  status=$?
  if [ $status -eq 1 ] && printf '%s' "$out" | grep -qF "op=flip works only for name=lazygit"; then
    pass "bad args fail with a clear message (op=flip on claude)"
  else
    fail "bad args message" "exit $status: $out"
  fi
}

# Real Lazygit 0.54.2 with lazygit/bridge.yml in a scratch pane, on a scratch git repo
# (lazygit/bridge.yml): q hides and Lazygit keeps running; Ctrl+Q quits and the layer goes.
# Its config dir is under the scratch HOME. Skipped when lazygit is not installed.
panel_real_lazygit_test() {
  local lg lgdir lgversion b out lb pid screen
  lg="$(command -v lazygit || true)"
  case "$lg" in
    /*) ;;
    *)
      echo "SKIP real Lazygit test: lazygit not found"
      return
      ;;
  esac
  lgdir="$(dirname "$lg")"
  mkdir -p "$scratch/lgrepo" "$scratch/Library/Application Support/lazygit" || die "mkdir lgrepo failed"
  /usr/bin/git -C "$scratch/lgrepo" init -q || die "git init failed"
  # Skip Lazygit's startup popups: the first-run intro (startuppopupversion) and the
  # "breaking changes" notes, shown when lastversion is empty or older (Lazygit 0.54.2
  # gui.go showBreakingChangesMessage). The global q also fires under a popup, so a q
  # sent under one would not show that q works from the main view.
  lgversion="$("$lg" --version | sed -n 's/.*version=\([0-9][0-9.]*\),.*/\1/p')"
  [ -n "$lgversion" ] || die "cannot read the Lazygit version"
  printf 'startuppopupversion: 5\nlastversion: %s\n' "$lgversion" >"$scratch/Library/Application Support/lazygit/state.yml"
  b="$(new_session panel-lazygit)"
  out="$(panel "$b" name=lazygit op=show cwd="$scratch/lgrepo" bin_dir="$lgdir" 2>&1)"
  lb="$(printf '%s' "$out" | "$JQ" -r .block_id 2>/dev/null)"
  if ! poll 100 fg_is "$b" "$lb" lazygit; then
    fail "real Lazygit did not start" "$out; $(sx capture -b "$lb" 2>&1 | head -n 5)"
    return
  fi
  lazygit_pid="$(process_of "$b" "$lb" | "$JQ" -r .foreground.pid)"
  pid="$lazygit_pid"
  # Its full command line, for the final cleanup's exact-match guard (test-rex.sh).
  lazygit_cmd="$(ps -p "$pid" -o command= 2>/dev/null)"
  # Wait for Lazygit to draw (keys sent before that are lost), then make sure no popup
  # is open: Lazygit draws a popup's title in its border, and every popup has a title.
  # "Keybindings: ?" is in the bottom options bar of the main view only; under a
  # popup that bar lists the popup's keys instead (checked with the breaking-changes
  # popup, scratch pane, Lazygit 0.54.2).
  poll 100 screen_has "$lb" "Keybindings: ?" || true
  sleep 0.3
  screen="$(sx capture -b "$lb" 2>&1)"
  if ! printf '%s' "$screen" | grep -qF "Keybindings: ?" || printf '%s' "$screen" | grep -qiF "breaking changes"; then
    fail "real Lazygit: the main view is not shown (a popup is open?) before q" "$(printf '%s' "$screen" | head -n 24)"
    return
  fi
  sx send-key -b "$lb" q >/dev/null || die "send-key q failed"
  if poll 100 label_state_is "$b" lazygit minimized && ps -p "$pid" >/dev/null 2>&1; then
    pass "real Lazygit: q runs bridge_panel op=hide from bridge.yml; the panel is minimized, Lazygit keeps running"
  else
    fail "real Lazygit: q hides" "$(window_of "$b"); $(sx capture -b "$lb" 2>&1 | tail -n 8)"
  fi
  panel "$b" name=lazygit op=show >/dev/null 2>&1
  sx send-key -b "$lb" ctrl+q >/dev/null || die "send-key ctrl+q failed"
  if poll 100 pid_gone "$pid" && poll 50 label_count_is "$b" lazygit 0; then
    pass "real Lazygit: Ctrl+Q quits; the block closes and the layer is gone"
  else
    fail "real Lazygit: Ctrl+Q quits" "$(window_of "$b")"
  fi
}

panel_tests() {
  panel_cycle_test
  panel_table_test
  panel_user_config_test
  panel_git_root_test
  panel_lock_test
  panel_empty_tiled_test
  panel_flip_test
  panel_flip_missing_test
  panel_docked_test
  panel_leftover_test
  panel_shared_leftover_test
  panel_replace_focus_test
  panel_args_test
  panel_real_lazygit_test
}

# Phase 2b: setup{ keys = true } alone, as the user's init.lua would have it.
panel_keys_tests() {
  local keymap_json want got b out status
  reload_with "$scratch/init-panel-keys.lua"
  if [ $reload_status -eq 0 ] && ! printf '%s' "$reload_output" | grep -qiE '^(warning|error)'; then
    pass "config reload (keys = true) on the scratch server, same instance, no warning"
  else
    fail "config reload (keys = true)" "exit $reload_status: $reload_output"
  fi
  keymap_json="$(sx keymap --json 2>&1)"
  want='[{"key":"cmd+i","action":"bridge_panel","args":{"name":"claude","op":"toggle"}},{"key":"cmd+l","action":"bridge_panel","args":{"name":"lazygit","op":"toggle"}},{"key":"cmd+u","action":"bridge_panel","args":{"name":"shell","op":"toggle"}},{"key":"shift+cmd+l","action":"bridge_panel","args":{"name":"lazygit","op":"flip"}}]'
  got="$(printf '%s' "$keymap_json" | "$JQ" -c '[.bindings[] | {key: .keys[0], action, args}] | sort_by(.key)' 2>&1)"
  if [ "$got" = "$want" ] && jq_true "$keymap_json" '(.diagnostics | length) == 0'; then
    pass "keys = true: rex keymap lists cmd+l, shift+cmd+l, cmd+u, cmd+i as action binds to bridge_panel"
  else
    fail "keys = true: the four binds" "got $got; diagnostics: $(printf '%s' "$keymap_json" | "$JQ" -c .diagnostics 2>&1)"
  fi

  b="$(new_session panel-keys)"
  out="$(sx do --json --origin key -s "$b" -b "$b" bridge_panel name=shell op=toggle 2>&1)"
  if jq_true "$out" '.action == "created"' && [ "$(count_label "$b" "shell drawer")" = 1 ]; then
    pass "keys = true: bridge_panel with origin=key (as a key press) creates the shell drawer"
  else
    fail "keys = true: origin=key run" "$out"
  fi

  out="$(panel "$b" name=lazygit op=show bin_dir="$scratch/bin" 2>&1)"
  status=$?
  if [ $status -ne 0 ] && printf '%s' "$out" | grep -qF "bin_dir" && [ "$(count_label "$b" lazygit)" = 0 ]; then
    pass "without test_actions, Rex rejects the test-only bin_dir arg (nothing created)"
  else
    fail "without test_actions, bin_dir is rejected" "exit $status: $out"
  fi
  printf '       %s\n' "$(printf '%s' "$out" | head -n 1 | cut -c1-160)"
}
