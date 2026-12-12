# Sourced by scripts/test-rex.sh only, which sets test_rex_main=yes before it sources this.
if [ "${test_rex_main:-}" != yes ]; then echo "scripts/lib/rex-send.inc.sh is part of scripts/test-rex.sh; run that script instead" >&2; return 2 2>/dev/null || exit 2; fi

# Send tests on the scratch server: a headless
# Neovim with the plugin sends to a stub "claude" pane through the real keys
# (<leader>aa, <leader>aA) and the real Rex calls (process, program_status, modes,
# format, write "GA", block.event paste, bridge_focus).
#
# Sourced by scripts/test-rex.sh after scripts/lib/rex-agents.inc.sh, never run alone:
# it uses their scratch server and helpers (sx, pass, fail, jq_true, die, new_session,
# poll, argv0_is_claude, status_is, $scratch, $repo, $JQ, $rex_bin, $SAFE_PATH, $sock).
#
# The stub "claude" (Perl, $0 = "claude") draws a synthetic Claude Code 2.1.337
# fullscreen frame (alternate screen, labelled top rule, "❯" + U+00A0, footer with
# "-- INSERT --" or no label for NORMAL, a permission dialog, or a transcript line
# "❯ text" with an ASCII space between two rules above a rule-less dialog), turns on bracketed
# paste (2004) and focus reports (1004), reports OSC 7501 status lines, and appends
# every byte it receives to a record file. In NORMAL it switches to INSERT when it
# receives "GA" (and, with "gaclear", clears its draft like a pending `d` would).
# The driver compares the exact bytes each step delivered (Rex focus reports
# ESC[I / ESC[O removed): one bracketed paste and nothing else, "GA" first in
# NORMAL, nothing at all for a dialog. The real `claude` binary is never run.
# shellcheck shell=bash

send_stub="$scratch/sendbin/claude"

write_send_stub() {
  mkdir -p "$scratch/sendbin" || die "mkdir sendbin failed"
  cat >"$send_stub" <<'STUB' || die "cannot write the send stub"
#!/usr/bin/perl
# Stub Claude Code for scripts/lib/rex-send.inc.sh. Args: CTL_FILE REC_FILE LABEL STUB_LOG
# CTL lines: "osc <OSC 7501 payload>", "mode insert|normal|dialog|transcript", "draft <text>", "gaclear",
#            "bpoff" / "bpon" (bracketed paste 2004 off / on)
use strict; use warnings; use IO::Select;
my ($ctl, $rec, $label, $stub_log) = @ARGV;
open(my $lh, '>>', $stub_log) or die "stub log: $!";
print $lh join("\t", 'claude-send', $$, $label), "\n";
close($lh);
$0 = "claude";
$| = 1;
system("/bin/stty", "raw", "-echo");
binmode(STDOUT); binmode(STDIN);
my $H = "\xe2\x94\x80";
my ($mode, $draft, $gaclear) = ("insert", "", 0);
sub frame {
  print "\e[H\e[2J";
  print " Claude Code v2.1.337 (send test stub)\r\n\r\n> an earlier conversation line\r\n\r\n";
  if ($mode eq "dialog") {
    print $H x 40, "\r\n Bash command\r\n   rm -rf build\r\n Do you want to proceed?\r\n";
    print " \xe2\x9d\xaf 1. Yes\r\n   2. No\r\n", $H x 40, "\r\n";
    return;
  }
  if ($mode eq "transcript") {
    # An earlier prompt echoed in the transcript ("❯" + ASCII space) between two
    # conversation rules, and an edit dialog below that has no rules of its own.
    print $H x 40, "\r\n\xe2\x9d\xaf fix the bug in app.lua\r\n", $H x 40, "\r\n";
    print " Edit file src/app.lua\r\n Do you want to make this edit?\r\n   Yes\r\n   No, and tell Claude what to do differently\r\n";
    return;
  }
  print $H x 30, " $label ", $H x 3, "\r\n";
  print "\xe2\x9d\xaf\xc2\xa0$draft\r\n";
  print $H x 40, "\r\n\r\n";
  my $tag = $mode eq "insert" ? "-- INSERT -- " : "";
  print "  $tag\xe2\x8f\xb5\xe2\x8f\xb5 auto mode on \xc2\xb7 1 background task\r\n\r\n  progress\r\n";
}
print "\e[?1049h\e[?2004h\e[?1004h";
frame();
open(my $rh, '>>', $rec) or die "rec: $!";
binmode($rh);
my $old = select($rh); $| = 1; select($old);
my $sel = IO::Select->new(\*STDIN);
my $last = "";
while (1) {
  if ($sel->can_read(0.05)) {
    my $buf;
    my $n = sysread(STDIN, $buf, 4096);
    exit 0 if !defined $n || $n == 0;
    print $rh $buf;
    if ($mode eq "normal" && index($buf, "GA") >= 0) {
      $mode = "insert";
      $draft = "" if $gaclear;
      frame();
    }
  }
  if (open(my $ch, '<', $ctl)) {
    local $/;
    my $c = <$ch>;
    close($ch);
    if (defined $c && $c ne $last) {
      $last = $c;
      $gaclear = 0;
      my @osc;
      for my $line (split /\n/, $c) {
        if ($line eq "exit") { print "\e[?1049l"; system("/bin/stty", "sane"); exit 0; }
        if ($line =~ /^osc (.*)$/) { push @osc, $1; }
        elsif ($line =~ /^mode (\w+)$/) { $mode = $1; }
        elsif ($line =~ /^draft ?(.*)$/) { $draft = $1; }
        elsif ($line eq "gaclear") { $gaclear = 1; }
        elsif ($line eq "bpoff") { print "\e[?2004l"; }
        elsif ($line eq "bpon") { print "\e[?2004h"; }
      }
      frame();
      print "\e]7501;$_\e\\" for @osc;
    }
  }
}
STUB
  chmod +x "$send_stub" || die "chmod send stub failed"
}

send_tests() {
  local nvim_bin own api work ddir npid i result step names leftover
  nvim_bin="$(command -v nvim || true)"
  case "$nvim_bin" in
    /*) ;;
    *)
      fail "send tests need nvim on PATH"
      return
      ;;
  esac
  write_send_stub
  mkdir -p "$scratch/send" "$scratch/send-home/.claude" "$scratch/rexbin" || die "mkdir send dirs failed"
  ln -sf "$rex_bin" "$scratch/rexbin/rex" || die "symlink rex failed"
  # Claude's settings in the SCRATCH home (the guard reads them).
  printf '{"editorMode":"vim","tui":"fullscreen"}\n' >"$scratch/send-home/.claude/settings.json"
  work="$scratch/send/work"
  mkdir -p "$work/src" || die "mkdir work failed"
  printf 'local a = 1\nlocal b = 2\nlocal c = 3\nreturn a + b + c\n' >"$work/src/app.lua"
  printf 'osc state=idle:app=claude-code\nmode insert\ndraft \n' >"$scratch/send/api.ctl"

  own="$(new_session send-nvim)" # its /bin/sleep block stands in for Neovim's block
  api="$(sx split -s "$own" -b "$own" --label api --shell none --focus=false --cwd "$work" --json -- \
    "$send_stub" "$scratch/send/api.ctl" "$scratch/send/api.rec" api "$scratch/stub.log" |
    "$JQ" -r '.block_ids[0]')"
  case "$api" in
    block:*) ;;
    *)
      fail "send stub did not start"
      return
      ;;
  esac
  poll 50 argv0_is_claude "$own" "$api" || fail "send stub: argv0 is not claude"
  poll 50 status_is "$own" "$api" idle || fail "send stub: no idle status"

  ddir="$scratch/send-driver"
  mkdir -p "$ddir" || die "mkdir send-driver failed"
  # env -i: no REX_* from this shell; REX_SERVER/REX_BLOCK name the scratch server.
  env -i HOME="$scratch/send-home" PATH="$scratch/rexbin:$SAFE_PATH" \
    REX_SERVER="unix://$sock" REX_BLOCK="$own" REX_BRIDGE_STATE="$scratch/state-send" \
    XDG_STATE_HOME="$scratch/send-home/state" XDG_CACHE_HOME="$scratch/send-home/cache" \
    XDG_DATA_HOME="$scratch/send-home/data" XDG_CONFIG_HOME="$scratch/send-home/config" \
    DRIVER_DIR="$ddir" STUB_BLOCK="$api" STUB_CTL="$scratch/send/api.ctl" STUB_REC="$scratch/send/api.rec" \
    WORK="$work" \
    "$nvim_bin" --headless --clean -l "$repo/tests/rex/send_driver.lua" >"$ddir/nvim.out" 2>&1 &
  npid=$!
  i=0
  while [ $i -lt 900 ] && ps -p "$npid" >/dev/null 2>&1; do
    sleep 0.1
    i=$((i + 1))
  done
  if ps -p "$npid" -o command= 2>/dev/null | grep -qF "send_driver.lua"; then
    kill "$npid" 2>/dev/null
    fail "the send driver did not finish in 90 s (killed by PID $npid)"
  fi
  wait "$npid" 2>/dev/null
  result="$(cat "$ddir/result.json" 2>/dev/null)"
  if jq_true "$result" '.exit == 0 and .stream_up == true and .target_ok == true'; then
    pass "send: headless Neovim inside (scratch) Rex, stream up, the stub is the only Claude in the tab"
  else
    fail "send: driver setup" "$result; $(tail -n 8 "$ddir/nvim.out" 2>&1)"
  fi
  names="$(printf '%s' "$result" | "$JQ" -r '.steps[]?.name' 2>/dev/null)"
  for step in insert normal pending dialog dialog_idle transcript no_bp jump; do
    if ! printf '%s\n' "$names" | grep -qx "$step"; then
      fail "send step $step did not run" "$(printf '%s' "$result" | "$JQ" -c '{error, steps: [.steps[]?.name]}' 2>&1)"
      continue
    fi
    if jq_true "$result" ".steps[] | select(.name == \"$step\") | .ok == true"; then
      pass "send $step: $(printf '%s' "$result" | "$JQ" -r ".steps[] | select(.name == \"$step\") | .title + \" [stub got: \" + (.got | @json) + \"]\"")"
    else
      fail "send $step" "$(printf '%s' "$result" | "$JQ" -c ".steps[] | select(.name == \"$step\")" 2>&1)"
    fi
  done
  # The fact behind the paste step: without 2004, Rex delivers a paste
  # unbracketed and turns LF into CR (Enter). This is why the pasted text never ends
  # with a line break and 2004 is read again right before the paste.
  if jq_true "$result" '.unbracketed_got == "a\rb\r"'; then
    pass "send: fact: a paste into a pane without 2004 arrives unbracketed with LF turned into CR"
  else
    fail "send: unbracketed paste fact" "$(printf '%s' "$result" | "$JQ" -c '.unbracketed_got' 2>&1)"
  fi
  if jq_true "$result" '.screen_nbsp == true'; then
    pass "send: Rex format (text, trim) keeps U+00A0 after ❯ on the stub's prompt line"
  else
    fail "send: NBSP after ❯ in format" "$(printf '%s' "$result" | "$JQ" -c '.screen_sample' 2>&1)"
  fi
  if jq_true "$result" '.locks_left == 0'; then
    pass "send: no STATE/locks/<target uuid> file left after the sends"
  else
    fail "send: lock files left" "$(ls -la "$scratch/state-send/locks" 2>&1)"
  fi
  leftover="$(ps -axo pid=,command= | grep -F "events -s $own" | grep -v grep || true)"
  if [ -z "$leftover" ]; then
    pass "send: no rex events process outlives the send driver"
  else
    fail "send: a rex events process outlived the send driver" "$leftover"
    for pid in $(printf '%s\n' "$leftover" | awk '{print $1}'); do
      # Exact PID, and only while it still streams this scratch block.
      if ps -p "$pid" -o command= 2>/dev/null | grep -qF "events -s $own"; then
        kill "$pid" 2>/dev/null
      fi
    done
  fi
  printf 'exit\n' >"$scratch/send/api.ctl"
}
