# Sourced by scripts/test-rex.sh only, which sets test_rex_main=yes before it sources this.
if [ "${test_rex_main:-}" != yes ]; then echo "scripts/lib/rex-agents.inc.sh is part of scripts/test-rex.sh; run that script instead" >&2; return 2 2>/dev/null || exit 2; fi

# Agent tests on the scratch server: bridge_focus, and the Neovim side (discovery,
# event stream, target, <leader>aj)
# against stub "claude" panes.
#
# Sourced by scripts/test-rex.sh after scripts/lib/rex-panels.inc.sh, never run alone:
# it uses their scratch server and helpers (sx, pass, fail, jq_true, die, new_session,
# panel, session_of, window_of, poll, $scratch, $repo, $JQ, $rex_bin, $SAFE_PATH).
#
# The stub "claude" (Perl) draws a synthetic Claude Code 2.1.337 fullscreen frame
# (alternate screen, labelled top rule, "❯" + U+00A0, footer), turns on bracketed
# paste (2004) and focus reports (1004), reports OSC 7501 status lines read from a
# control file, and appends every byte it receives to a record file. Its $0 is
# "claude", so Rex reports argv0 "claude", which is how the plugin recognises Claude
# (the real Claude's process name is its version string). It ends when its pty
# closes (the scratch server stops) or the control file says "exit".
# The real `claude` binary is never run.
# shellcheck shell=bash

agent_stub="$scratch/agentbin/claude"

write_agent_stub() {
  mkdir -p "$scratch/agentbin" || die "mkdir agentbin failed"
  cat >"$agent_stub" <<'STUB' || die "cannot write the agent stub"
#!/usr/bin/perl
# Stub Claude Code for scripts/lib/rex-agents.inc.sh. Args: CTL_FILE REC_FILE LABEL STUB_LOG
use strict; use warnings; use IO::Select;
my ($ctl, $rec, $label, $stub_log) = @ARGV;
open(my $lh, '>>', $stub_log) or die "stub log: $!";
print $lh join("\t", 'claude-tui', $$, $label), "\n";
close($lh);
$0 = "claude";
$| = 1;
system("/bin/stty", "raw", "-echo");
binmode(STDOUT); binmode(STDIN);
my $H = "\xe2\x94\x80";
print "\e[?1049h\e[?2004h\e[?1004h\e[H\e[2J";
print " Claude Code v2.1.337 (test stub)\r\n\r\n> an earlier conversation line\r\n\r\n";
print $H x 30, " $label ", $H x 3, "\r\n";
print "\xe2\x9d\xaf\xc2\xa0\r\n";
print $H x 40, "\r\n";
print "\r\n  -- INSERT -- \xe2\x8f\xb5\xe2\x8f\xb5 auto mode on \xc2\xb7 1 background task\r\n\r\n";
open(my $rh, '>>', $rec) or die "rec: $!";
binmode($rh);
my $old = select($rh); $| = 1; select($old);
my $sel = IO::Select->new(\*STDIN);
my $last = "";
while (1) {
  if ($sel->can_read(0.1)) {
    my $buf;
    my $n = sysread(STDIN, $buf, 4096);
    exit 0 if !defined $n || $n == 0;
    print $rh $buf;
  }
  if (open(my $ch, '<', $ctl)) {
    local $/;
    my $c = <$ch>;
    close($ch);
    if (defined $c && $c ne $last) {
      $last = $c;
      for my $line (split /\n/, $c) {
        next if $line eq "";
        if ($line eq "exit") { print "\e[?1049l"; system("/bin/stty", "sane"); exit 0; }
        print "\e]7501;$line\e\\";
      }
    }
  }
}
STUB
  chmod +x "$agent_stub" || die "chmod agent stub failed"
}

# split_stub BLOCK LABEL NAME: a stub claude split next to BLOCK (no focus);
# prints the new block id. Control file $scratch/agents/NAME.ctl, record NAME.rec.
split_stub() {
  local b="$1" label="$2" name="$3" id
  id="$(sx split -s "$b" -b "$b" --label "$label" --shell none --focus=false --json -- \
    "$agent_stub" "$scratch/agents/$name.ctl" "$scratch/agents/$name.rec" "$label" "$scratch/stub.log" |
    "$JQ" -r '.block_ids[0]')"
  case "$id" in
    block:*) printf '%s' "$id" ;;
    *) die "split_stub $name failed" ;;
  esac
}

# window_stub BLOCK LABEL NAME: a stub claude in a new window (tab) of BLOCK's session.
window_stub() {
  local b="$1" label="$2" name="$3" id
  id="$(sx run -s "$b" --label "$label" --shell none --focus=false --json -- \
    "$agent_stub" "$scratch/agents/$name.ctl" "$scratch/agents/$name.rec" "$label" "$scratch/stub.log" |
    "$JQ" -r '.block_ids[0]')"
  case "$id" in
    block:*) printf '%s' "$id" ;;
    *) die "window_stub $name failed" ;;
  esac
}

# True when the stub's record file holds nothing but focus reports (ESC[I, ESC[O),
# i.e. no CR, no Esc of ours, no text: discovery and jumping never type into a pane.
only_focus_reports() {
  [ -f "$1" ] || return 1
  /usr/bin/perl -0777 -ne 's/\e\[[IO]//g; exit(length($_) ? 1 : 0)' "$1"
}

focus_of() {
  sx do --json -s "$1" -b "$1" bridge_focus "${@:2}"
}

argv0_is_claude() {
  sx api call -s "$1" block.method "{\"block_id\":\"$2\",\"method\":\"process\",\"args\":{}}" 2>/dev/null |
    "$JQ" -e '.foreground.argv0 == "claude"' >/dev/null 2>&1
}

status_is() {
  sx api call -s "$1" block.method "{\"block_id\":\"$2\",\"method\":\"program_status\",\"args\":{}}" 2>/dev/null |
    "$JQ" -e --arg s "$3" '.records[0].state == $s' >/dev/null 2>&1
}

bridge_focus_tests() {
  local b api panel_json panel_block tests win other out status view
  b="$(new_session agents-focus)"
  printf 'state=idle:app=claude-code\n' >"$scratch/agents/f-api.ctl"
  api="$(split_stub "$b" api f-api)"
  poll 50 argv0_is_claude "$b" "$api" || fail "stub api did not start" "$(window_of "$b")"

  # A hidden Claude panel (bridge_panel stub), then bridge_focus restores and focuses it.
  panel_json="$(panel "$b" name=claude op=ensure bin_dir="$scratch/bin" 2>&1)"
  panel_block="$(printf '%s' "$panel_json" | "$JQ" -r .block_id)"
  panel "$b" name=claude op=hide bin_dir="$scratch/bin" >/dev/null 2>&1
  if ! label_state_is "$b" claude minimized; then
    fail "bridge_focus setup: claude panel hidden" "$panel_json; $(window_of "$b")"
  fi
  out="$(focus_of "$b" block="$panel_block" 2>&1)"
  status=$?
  view="$(sx api call -s "$b" session.view)"
  if [ $status -eq 0 ] && jq_true "$out" ".action == \"focused\" and .restored == true and .block_id == \"$panel_block\"" &&
    jq_true "$view" "(.windows[0].focused_block_id == \"$panel_block\") and ([.windows[0].layers[] | select(.blocks[].block_id == \"$panel_block\") | .state // \"normal\"] == [\"normal\"])"; then
    pass "bridge_focus on a hidden Claude panel: restored, shown and focused"
  else
    fail "bridge_focus on a hidden Claude panel" "exit $status: $out; $(window_of "$b")"
  fi

  # A Claude in another tab: bridge_focus switches the active window.
  printf 'state=working:app=claude-code\n' >"$scratch/agents/f-tests.ctl"
  tests="$(window_stub "$b" tests f-tests)"
  win="$(sx api call -s "$b" session.view | "$JQ" -r --arg t "$tests" '.windows[] | select(.layers[].blocks[].block_id == $t) | .window_id')"
  out="$(focus_of "$b" block="$tests" 2>&1)"
  status=$?
  view="$(sx api call -s "$b" session.view)"
  if [ $status -eq 0 ] && jq_true "$out" ".action == \"focused\" and .window_id == \"$win\"" &&
    jq_true "$view" ".active_window_id == \"$win\""; then
    pass "bridge_focus on a Claude in another tab: that tab becomes active"
  else
    fail "bridge_focus on a Claude in another tab" "exit $status: $out; active $(printf '%s' "$view" | "$JQ" -r .active_window_id), want $win"
  fi

  # Back to the first tab's stub; the stub then saw only focus reports.
  focus_of "$b" block="$api" >/dev/null 2>&1
  other="$(new_session agents-other)"
  out="$(focus_of "$b" block="$other" 2>&1)"
  status=$?
  if [ $status -eq 0 ] && jq_true "$out" ".action == \"gone\" and .block_id == \"$other\""; then
    pass "bridge_focus on a block of another session -> {action = gone}, nothing focused there"
  else
    fail "bridge_focus on a block of another session -> gone" "exit $status: $out"
  fi

  out="$(focus_of "$b" 2>&1)"
  status=$?
  if [ $status -ne 0 ] && printf '%s' "$out" | grep -qF "bridge_focus: block is required"; then
    pass "bridge_focus without block -> error \"block is required\" (checked by the action)"
  else
    fail "bridge_focus without block -> error" "exit $status: $out"
  fi

  out="$(focus_of "$b" block="$api" zoom=true 2>&1)"
  status=$?
  if [ $status -ne 0 ] && printf '%s' "$out" | grep -qF 'no argument named "zoom"'; then
    pass "bridge_focus declares only block (an undeclared arg is refused by Rex)"
  else
    fail "bridge_focus declares only block" "exit $status: $out"
  fi

  sleep 0.3
  if only_focus_reports "$scratch/agents/f-api.rec" && [ -s "$scratch/agents/f-api.rec" ]; then
    pass "stub Claude got only focus reports (ESC[I/ESC[O, sent by Rex on a focus change): no CR, no Esc, no text"
  else
    fail "stub Claude got only focus reports" "$(od -c "$scratch/agents/f-api.rec" 2>&1 | head -5)"
  fi
}

# One headless Neovim (the plugin, --clean) pointed at the SCRATCH server only.
neovim_agents_tests() {
  local own api tests logs ddir nvim_bin npid i result scan uuid view leftover
  nvim_bin="$(command -v nvim || true)"
  case "$nvim_bin" in
    /*) ;;
    *)
      fail "neovim agents tests need nvim on PATH"
      return
      ;;
  esac
  own="$(new_session agents-nvim)" # its /bin/sleep block stands in for Neovim's block
  printf 'state=idle:app=claude-code\n' >"$scratch/agents/n-api.ctl"
  printf 'state=working:app=claude-code\nid=t1:state=working:title=dGFzaw\n' >"$scratch/agents/n-tests.ctl"
  api="$(split_stub "$own" api n-api)"
  tests="$(window_stub "$own" tests n-tests)"
  logs="$(sx split -s "$own" -b "$own" --label logs --shell none --focus=false --json -- /bin/sleep 3600 | "$JQ" -r '.block_ids[0]')"
  poll 50 argv0_is_claude "$own" "$api" || fail "stub api did not start"
  poll 50 argv0_is_claude "$own" "$tests" || fail "stub tests did not start"
  poll 50 status_is "$own" "$tests" working || fail "stub tests did not report working"

  mkdir -p "$scratch/rexbin" "$scratch/nvim-home" "$scratch/driver" || die "mkdir failed"
  ln -sf "$rex_bin" "$scratch/rexbin/rex" || die "symlink rex failed"
  ddir="$scratch/driver"
  # env -i: no REX_* from this shell; REX_SERVER/REX_BLOCK name the scratch server.
  env -i HOME="$scratch/nvim-home" PATH="$scratch/rexbin:$SAFE_PATH" \
    REX_SERVER="unix://$sock" REX_BLOCK="$own" REX_BRIDGE_STATE="$scratch/state" \
    XDG_STATE_HOME="$scratch/nvim-home/state" XDG_CACHE_HOME="$scratch/nvim-home/cache" \
    XDG_DATA_HOME="$scratch/nvim-home/data" XDG_CONFIG_HOME="$scratch/nvim-home/config" \
    DRIVER_DIR="$ddir" \
    "$nvim_bin" --headless --clean -l "$repo/tests/rex/agents_driver.lua" >"$ddir/nvim.out" 2>&1 &
  npid=$!

  poll 200 test -f "$ddir/scan.json" || fail "driver wrote no scan.json" "$(cat "$ddir/nvim.out" 2>&1)"
  scan="$(cat "$ddir/scan.json" 2>/dev/null)"
  if jq_true "$scan" "(.list | length) == 2 and
      (.list[0].block_id == \"$api\" and .list[0].name == \"api\" and .list[0].shown == \"idle\" and .list[0].same_tab == true and .list[0].claude == true) and
      (.list[1].block_id == \"$tests\" and .list[1].shown == \"working\" and .list[1].same_tab == false and .list[1].tab == 2 and .list[1].tasks == 1)"; then
    pass "Neovim discovery: session.view + process/program_status finds both stub Claudes (this tab idle, tab 2 working, 1 task); the plain sleep pane is not listed"
  else
    fail "Neovim discovery of the stub Claudes" "$scan"
  fi

  poll 100 test -f "$ddir/ready" || fail "driver never got ready"
  printf 'state=blocked:kind=permission:app=claude-code:msg=QWxsb3c/\n' >"$scratch/agents/n-api.ctl"
  : >"$ddir/changed"

  i=0
  while [ $i -lt 600 ] && ps -p "$npid" >/dev/null 2>&1; do
    sleep 0.1
    i=$((i + 1))
  done
  if ps -p "$npid" -o command= 2>/dev/null | grep -qF "agents_driver.lua"; then
    kill "$npid" 2>/dev/null
    fail "the Neovim driver did not finish in 60 s (killed by PID $npid)"
  fi
  wait "$npid" 2>/dev/null
  result="$(cat "$ddir/result.json" 2>/dev/null)"

  if jq_true "$result" '.exit == 0 and .enabled == true and .steps.stream_up == true'; then
    pass "Neovim: setup() inside (scratch) Rex starts the rex events stream and the first scan"
  else
    fail "Neovim setup + stream" "$result; $(tail -n 5 "$ddir/nvim.out" 2>&1)"
  fi
  if jq_true "$result" '.steps.event_seen == true and .badge == "claude: api needs you"'; then
    pass "Neovim: an OSC 7501 blocked report reaches the cache through the stream; badge \"claude: api needs you\""
  else
    fail "Neovim: event through the stream + badge" "$(printf '%s' "$result" | "$JQ" -c '{steps, badge}' 2>&1)"
  fi
  uuid="${own#block:}"
  view="$(sx api call -s "$own" session.view)"
  if jq_true "$result" ".focused.outcome == \"focused\" and .focused.block == \"$api\" and .target.block_id == \"$api\" and .target.how == \"auto\"" &&
    jq_true "$view" ".windows[0].focused_block_id == \"$api\"" &&
    "$JQ" -e ".block_id == \"$api\"" "$scratch/state/target-$uuid.json" >/dev/null 2>&1; then
    pass "Neovim <leader>aj: the only Claude in this tab becomes the target (STATE/target-<nvim block uuid>.json) and bridge_focus focuses it"
  else
    fail "Neovim <leader>aj" "$(printf '%s' "$result" | "$JQ" -c '{focused, target, error}' 2>&1); focused in view: $(printf '%s' "$view" | "$JQ" -r '.windows[0].focused_block_id')"
  fi
  if jq_true "$result" '[.keys.set[] | select(. == "n <leader>as" or . == "n <leader>aj")] | length == 2'; then
    pass "Neovim: <leader>as and <leader>aj are set inside Rex"
  else
    fail "Neovim: <leader>as and <leader>aj set" "$(printf '%s' "$result" | "$JQ" -c .keys 2>&1)"
  fi

  leftover="$(ps -axo pid=,command= | grep -F "events -s $own" | grep -v grep || true)"
  if [ -z "$leftover" ]; then
    pass "no rex events process outlives the Neovim driver"
  else
    fail "a rex events process outlived the Neovim driver" "$leftover"
    for pid in $(printf '%s\n' "$leftover" | awk '{print $1}'); do
      # Exact PID, and only while it still streams this scratch block.
      if ps -p "$pid" -o command= 2>/dev/null | grep -qF "events -s $own"; then
        kill "$pid" 2>/dev/null
      fi
    done
  fi
  sleep 0.3
  if only_focus_reports "$scratch/agents/n-api.rec" && only_focus_reports "$scratch/agents/n-tests.rec"; then
    pass "Neovim discovery and jump typed nothing into the stub Claudes (only Rex focus reports: no CR, no Esc, no text)"
  else
    fail "Neovim typed into a stub Claude" "$(od -c "$scratch/agents/n-api.rec" 2>&1 | head -3); $(od -c "$scratch/agents/n-tests.rec" 2>&1 | head -3)"
  fi
  neovim_leave_test "$nvim_bin" "$own" "$api" "$logs"
}

# no_stream_for BLOCK: true when no `rex events -s BLOCK` process runs.
no_stream_for() {
  ! ps -axo command= | grep -F "events -s $1" | grep -qv grep
}

# The real exit path: a second headless Neovim (DRIVER_MODE=leave) counts its rex
# processes while this script changes the focus 4 times, then quits with :qa!
# (VimLeavePre must stop its stream; the driver does not call watch.stop()).
neovim_leave_test() {
  local nvim_bin="$1" own="$2" api="$3" logs="$4" ddir npid i result leftover
  ddir="$scratch/driver-leave"
  mkdir -p "$ddir" || die "mkdir driver-leave failed"
  env -i HOME="$scratch/nvim-home" PATH="$scratch/rexbin:$SAFE_PATH" \
    REX_SERVER="unix://$sock" REX_BLOCK="$own" REX_BRIDGE_STATE="$scratch/state" \
    XDG_STATE_HOME="$scratch/nvim-home/state" XDG_CACHE_HOME="$scratch/nvim-home/cache" \
    XDG_DATA_HOME="$scratch/nvim-home/data" XDG_CONFIG_HOME="$scratch/nvim-home/config" \
    DRIVER_DIR="$ddir" DRIVER_MODE=leave \
    "$nvim_bin" --headless --clean -l "$repo/tests/rex/agents_driver.lua" >"$ddir/nvim.out" 2>&1 &
  npid=$!
  poll 200 test -f "$ddir/leave-ready" || fail "leave driver never got ready" "$(cat "$ddir/nvim.out" 2>&1)"
  for i in 1 2 3 4; do
    if [ $((i % 2)) -eq 1 ]; then
      focus_of "$own" block="$logs" >/dev/null 2>&1
    else
      focus_of "$own" block="$api" >/dev/null 2>&1
    fi
    sleep 0.3
  done
  : >"$ddir/focused"
  i=0
  while [ $i -lt 300 ] && ps -p "$npid" >/dev/null 2>&1; do
    sleep 0.1
    i=$((i + 1))
  done
  if ps -p "$npid" -o command= 2>/dev/null | grep -qF "agents_driver.lua"; then
    kill "$npid" 2>/dev/null
    fail "the leave driver did not quit in 30 s (killed by PID $npid)"
  fi
  wait "$npid" 2>/dev/null
  result="$(cat "$ddir/result-leave.json" 2>/dev/null)"
  if jq_true "$result" '.exit == 0 and .stream_up == true and .focused_seen == true and .counts.views >= 1 and .counts.block_reads == 0 and .agents == 2'; then
    pass "Neovim: 4 focus changes re-read session.view only (light scan), no process/program_status of known blocks: $(printf '%s' "$result" | "$JQ" -c .counts)"
  else
    fail "Neovim: focus changes re-read known blocks" "$result; $(tail -n 5 "$ddir/nvim.out" 2>&1)"
  fi
  if poll 30 no_stream_for "$own"; then
    pass "Neovim :qa! (VimLeavePre, no explicit stop) leaves no rex events process behind"
  else
    leftover="$(ps -axo pid=,command= | grep -F "events -s $own" | grep -v grep || true)"
    fail "a rex events process outlived :qa!" "$leftover"
    for pid in $(printf '%s\n' "$leftover" | awk '{print $1}'); do
      # Exact PID, and only while it still streams this scratch block.
      if ps -p "$pid" -o command= 2>/dev/null | grep -qF "events -s $own"; then
        kill "$pid" 2>/dev/null
      fi
    done
  fi
}

agents_tests() {
  mkdir -p "$scratch/agents" || die "mkdir agents failed"
  write_agent_stub
  bridge_focus_tests
  neovim_agents_tests
}
