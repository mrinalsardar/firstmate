#!/usr/bin/env bash
# tests/fm-tmux-layout.test.sh - the tmux `captain-workers` pane layout.
#
# Drives bin/backends/tmux.sh, bin/fm-spawn.sh, and bin/fm-teardown.sh against a
# REAL tmux server on a private socket (`-L`), so geometry, pane identity, and
# tmux's own target matching are observed rather than assumed. A `tmux` shim on
# PATH reaches that server and can fail one chosen subcommand for fault cases.
# The server starts with non-default base-index and pane-base-index, because
# nothing here may depend on a window or pane index.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
REAL_TMUX=$(command -v tmux)
SOCKET="fm-layout-$$"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-layout.XXXXXX")
LAB=$(cd "$LAB" && pwd -P)
unset TMUX TMUX_PANE

fail() { printf 'not ok - %s\n' "$1" >&2; cleanup_all; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

cleanup_all() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  # A spawn leaves its hooks directory read-only and a per-task temp root.
  [ -n "${LAB:-}" ] && { chmod -R u+w "$LAB" 2>/dev/null; rm -rf "$LAB"; }
  [ -z "${SM_SPAWNED:-}" ] || { chmod -R u+w /tmp/fm-e2e-sm 2>/dev/null; rm -rf /tmp/fm-e2e-sm; }
  fm_test_cleanup
}
trap cleanup_all EXIT

mkdir -p "$LAB/shim" "$LAB/state" "$LAB/cfg" "$LAB/wts"
cat > "$LAB/tmux.conf" <<'CONF'
set -g base-index 3
set -g pane-base-index 7
set -g default-command "bash --norc --noprofile"
set -g default-shell /bin/sh
CONF
cat > "$LAB/shim/tmux" <<SH
#!/usr/bin/env bash
if [ -n "\${FM_SHIM_FAIL:-}" ] && [ "\${1:-}" = "\$FM_SHIM_FAIL" ]; then
  echo "server exited unexpectedly" >&2
  exit 1
fi
exec "$REAL_TMUX" -f "$LAB/tmux.conf" -L "$SOCKET" "\$@"
SH
# The pane's `treehouse get`: enter the worktree prepared for this endpoint.
cat > "$LAB/shim/treehouse" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = get ] || exit 0
name=\$(tmux display-message -p -t "\$TMUX_PANE" '#{@fm_endpoint}')
[ -n "\$name" ] || name=\$(tmux display-message -p -t "\$TMUX_PANE" '#{window_name}')
cd "$LAB/wts/\$name" || exit 1
exec bash --norc --noprofile
SH
chmod +x "$LAB/shim/tmux" "$LAB/shim/treehouse"
PATH="$LAB/shim:$PATH"
export PATH

export FM_STATE_OVERRIDE="$LAB/state" FM_HOME="$LAB"
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source tmux || fail "fm_backend_source tmux failed"

CAP=
fresh_server() {  # [rows]
  tmux kill-server >/dev/null 2>&1 || true
  tmux new-session -d -s s -x 200 -y "${1:-50}" -n main || fail "new-session failed"
  CAP=$(tmux list-panes -t s:main -F '#{pane_id}')
}

mk() { fm_backend_tmux_create_pane s "$1" "$LAB" "$CAP"; }
pane_field() { tmux display-message -p -t "$1" "#{$2}"; }
window_count() { tmux list-windows -t s -F x | wc -l | tr -d ' '; }
pane_count() { tmux list-panes -t s:main -F x | wc -l | tr -d ' '; }

wait_for() {  # <target> <text>
  local i=0
  while [ "$i" -lt 100 ]; do
    case "$(fm_backend_tmux_capture "$1" 100 2>/dev/null)" in *"$2"*) return 0 ;; esac
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# assert_layout <workers>: captain left at full height, <workers> tagged panes
# stacked in one column to its right, all in the captain's window.
assert_layout() {
  local want=$1 rows cap_width win_height column count lefts heights min max
  [ "$(pane_field "$CAP" pane_left)" = 0 ] || fail "captain left the left edge"
  [ "$(pane_field "$CAP" pane_top)" = 0 ] || fail "captain left the top"
  win_height=$(pane_field "$CAP" window_height)
  [ "$(pane_field "$CAP" pane_height)" = "$win_height" ] || fail "captain is not full height"
  [ "$(pane_field "$CAP" pane_active)" = 1 ] || fail "captain lost focus"
  cap_width=$(pane_field "$CAP" pane_width)
  rows=$(tmux list-panes -t "$CAP" -F '#{pane_id}|#{pane_left}|#{pane_top}|#{pane_height}|#{@fm_endpoint}|#{pane_index}')
  column=$(printf '%s\n' "$rows" | awk -F'|' '$5 != ""')
  count=$(printf '%s' "$column" | grep -c . || true)
  [ "$count" = "$want" ] || fail "expected $want workers, got $count: $rows"
  [ "$want" -gt 0 ] || return 0
  lefts=$(printf '%s\n' "$column" | cut -d'|' -f2 | sort -u)
  [ "$lefts" = "$((cap_width + 1))" ] || fail "workers are not one column right of the captain: $rows"
  [ "$(printf '%s\n' "$column" | cut -d'|' -f3 | sort -u | wc -l | tr -d ' ')" = "$want" ] \
    || fail "workers are not stacked: $rows"
  heights=$(printf '%s\n' "$column" | cut -d'|' -f4 | sort -n)
  min=$(printf '%s\n' "$heights" | head -1)
  max=$(printf '%s\n' "$heights" | tail -1)
  [ $((max - min)) -lt "$want" ] || fail "worker heights are uneven: $rows"
}

# --- configuration ------------------------------------------------------------

[ "$(fm_backend_tmux_layout "$LAB/cfg")" = windows ] || fail "absent config is not windows"
for value in windows captain-workers; do
  printf '%s\n' "$value" > "$LAB/cfg/tmux-layout"
  [ "$(fm_backend_tmux_layout "$LAB/cfg")" = "$value" ] || fail "explicit $value not read"
done
printf 'captain-workers\r\n' > "$LAB/cfg/tmux-layout"
[ "$(fm_backend_tmux_layout "$LAB/cfg")" = captain-workers ] || fail "CRLF ending rejected"
for value in 'panes' '' 'windows captain-workers' 'Windows'; do
  printf '%s\n' "$value" > "$LAB/cfg/tmux-layout"
  if out=$(fm_backend_tmux_layout "$LAB/cfg" 2>&1); then fail "invalid '$value' accepted"; fi
  case "$out" in *"invalid tmux layout"*) ;; *) fail "unclear error for '$value': $out" ;; esac
done
rm "$LAB/cfg/tmux-layout"
mkdir "$LAB/cfg/tmux-layout"
fm_backend_tmux_layout "$LAB/cfg" >/dev/null 2>&1 && fail "directory accepted as config"
rmdir "$LAB/cfg/tmux-layout"
pass "config: absent, both values, and invalid content"

# --- geometry -----------------------------------------------------------------

fresh_server
windows_before=$(window_count)
ids=()
for n in 1 2 3 4; do
  id=$(mk "fm-w$n") || fail "worker $n was not created"
  case "$id" in %[0-9]*) ;; *) fail "not a pane id: $id" ;; esac
  ids+=("$id")
  assert_layout "$n"
  [ "$(window_count)" = "$windows_before" ] || fail "a window was created"
  [ "$(pane_field "$id" window_id)" = "$(pane_field "$CAP" window_id)" ] || fail "worker in another window"
  [ "$(fm_tmux_resolve_target "s:fm-w$n")" = "$id" ] || fail "handle does not resolve to $id"
done
tops=$(for id in "${ids[@]}"; do pane_field "$id" pane_top; done)
[ "$tops" = "$(printf '%s\n' "$tops" | sort -n)" ] || fail "workers are not in creation order: $tops"
pass "geometry: captain stays left; four workers stack on the right in one window"

# --- duplicate ----------------------------------------------------------------

mk fm-w2 >/dev/null 2>&1 && fail "duplicate worker accepted"
tmux new-window -d -t s: -n fm-legacy
mk fm-legacy >/dev/null 2>&1 && fail "worker accepted beside a same-named window"
tmux kill-window -t s:=fm-legacy
assert_layout 4
pass "retry: a duplicate pane or same-named window is refused"

# --- endpoint isolation -------------------------------------------------------

for n in 1 2 3; do wait_for "s:fm-w$n" '$' || fail "worker $n shell not ready"; done
fm_backend_tmux_send_text_line s:fm-w2 "printf 'only-%s\\n' two" || fail "send failed"
wait_for s:fm-w2 only-two || fail "worker 2 did not run its text"
for other in s:fm-w1 s:fm-w3 "$CAP"; do
  case "$(fm_backend_tmux_capture "$other" 100)" in *only-two*) fail "text reached $other" ;; esac
done
verdict=$(fm_backend_tmux_send_text_submit s:fm-w3 "printf 'only-%s\\n' three" 2 0.2 0.2)
[ "$verdict" != send-failed ] || fail "submit failed"
wait_for s:fm-w3 only-three || fail "worker 3 did not receive the submitted text"
case "$(fm_backend_tmux_capture s:fm-w2 100)" in *only-three*) fail "submit reached worker 2" ;; esac
fm_backend_tmux_send_literal s:fm-w1 "mkdir -p '$LAB/cwd1' && cd '$LAB/cwd1'" || fail "literal failed"
fm_backend_tmux_send_key s:fm-w1 Enter || fail "key failed"
for _ in $(seq 1 50); do
  [ "$(fm_backend_tmux_current_path s:fm-w1)" = "$LAB/cwd1" ] && break
  sleep 0.1
done
[ "$(fm_backend_tmux_current_path s:fm-w1)" = "$LAB/cwd1" ] || fail "wrong cwd"
[ "$(fm_backend_tmux_current_path s:fm-w2)" != "$LAB/cwd1" ] || fail "cwd leaked between panes"
pass "endpoints: send, submit, key, capture, and cwd each reach one worker"

# --- liveness, crash, restart -------------------------------------------------

STANDIN=$(fm_agent_standin "$LAB/standin") || STANDIN=
if [ -n "$STANDIN" ]; then
  mkdir -p "$LAB/bin"
  ln -sf "$STANDIN" "$LAB/bin/claude"
  wait_state() {  # <handle> <state>
    local i=0
    while [ "$i" -lt 60 ]; do
      [ "$(fm_backend_agent_state tmux "$1")" = "$2" ] && return 0
      sleep 0.1
      i=$((i + 1))
    done
    return 1
  }
  for _ in first restarted; do
    fm_backend_tmux_send_text_line s:fm-w1 "$LAB/bin/claude 600"
    wait_state s:fm-w1 alive || fail "agent pane not alive: $(fm_backend_agent_state tmux s:fm-w1)"
    [ "$(fm_backend_agent_state tmux s:fm-w2)" = dead ] || fail "sibling not independently dead"
    fm_backend_tmux_send_key s:fm-w1 C-c
    wait_state s:fm-w1 dead || fail "crashed agent pane not dead"
    [ "$(fm_tmux_resolve_target s:fm-w1)" = "${ids[0]}" ] || fail "restart moved the endpoint"
  done
  pass "lifecycle: per-pane liveness; a crashed agent reads dead and restarts in its pane"
else
  echo "skip: no stand-in binary for liveness cases"
fi

# --- teardown -----------------------------------------------------------------

fm_backend_kill tmux s:fm-w2 || fail "kill failed"
assert_layout 3
fm_backend_target_exists tmux s:fm-w2 && fail "killed worker still exists"
for n in 1 3 4; do fm_backend_target_exists tmux "s:fm-w$n" || fail "worker $n was lost"; done
fm_backend_kill tmux s:fm-w2 || fail "re-kill of a gone worker failed"
[ "$(window_count)" = "$windows_before" ] || fail "teardown changed the windows"
pass "teardown: closes one pane, evens the column, and is idempotent"

tmux kill-pane -t "${ids[2]}"
[ "$(fm_backend_agent_state tmux s:fm-w3)" = missing ] || fail "manually closed worker not missing"
fm_backend_kill tmux s:fm-w3 || fail "kill after manual close failed"
mk fm-w5 >/dev/null || fail "worker after manual close failed"
assert_layout 3
for n in 1 4 5; do fm_backend_kill tmux "s:fm-w$n" || fail "final kill $n"; done
assert_layout 0
[ "$(pane_count)" = 1 ] || fail "captain is not alone"
mk fm-w6 >/dev/null || fail "first worker after empty column failed"
assert_layout 1
pass "lifecycle: manual close reads missing; the column rebuilds after it empties"

# --- unsafe tmux target matching ----------------------------------------------

fresh_server
tmux new-window -d -t s: -n fm-10
mk fm-live >/dev/null || fail "create failed"
fm_backend_tmux_send_text_line s:fm-1 "echo stray" 2>/dev/null && fail "dead handle prefix-matched fm-10"
tmux send-keys -t "$CAP" -l 'CAPTAIN-SECRET'
sleep 0.3
if out=$(fm_backend_tmux_capture s:fm-gone 100 2>/dev/null); then fail "dead handle captured: $out"; fi
fm_backend_tmux_current_path s:fm-gone >/dev/null 2>&1 && fail "dead handle answered a cwd"
[ "$(fm_backend_tmux_send_text_submit s:fm-gone hi 1 0.1 0.1 2>/dev/null)" = send-failed ] \
  || fail "submit to a dead handle did not fail"
case "$(tmux capture-pane -p -t s:fm-10)" in *stray*) fail "text reached the neighbor window" ;; esac
fm_backend_tmux_capture s:fm-10 5 >/dev/null || fail "windows-mode handle broke"
pass "safety: a dead handle never reaches the captain or a prefix-named window"

# --- unreadable and ambiguous inventory ---------------------------------------

[ "$(FM_SHIM_FAIL=list-panes fm_backend_agent_state tmux s:fm-live)" = unreadable ] \
  || fail "unreadable inventory not unreadable"
FM_SHIM_FAIL=list-panes fm_backend_kill tmux s:fm-live 2>/dev/null && fail "kill succeeded unread"
fm_backend_target_exists tmux s:fm-live || fail "worker lost after refused kill"
other=$(tmux split-window -d -t "$CAP" -P -F '#{pane_id}')
tmux set-option -p -t "$other" @fm_endpoint fm-live
[ "$(fm_backend_agent_state tmux s:fm-live)" = ambiguous ] || fail "duplicate tag not ambiguous"
fm_backend_kill tmux s:fm-live 2>/dev/null && fail "kill succeeded on a duplicate tag"
[ "$(pane_count)" = 3 ] || fail "ambiguous kill removed a pane"
pass "safety: unreadable and duplicate-tag endpoints refuse"

# --- captain and creation failures --------------------------------------------

fresh_server
fm_backend_tmux_create_pane s fm-x "$LAB" %999 >/dev/null 2>&1 && fail "missing captain accepted"
fm_backend_tmux_create_pane s fm-x "$LAB" '' >/dev/null 2>&1 && fail "empty captain accepted"
tmux new-session -d -s elsewhere
fm_backend_tmux_create_pane elsewhere fm-x "$LAB" "$CAP" >/dev/null 2>&1 && fail "foreign session accepted"
[ "$(tmux list-panes -a -F x | wc -l | tr -d ' ')" = 2 ] || fail "a refused create left a pane"
worker=$(mk fm-a) || fail "create failed"
fm_backend_tmux_create_pane s fm-x "$LAB" "$worker" >/dev/null 2>&1 && fail "worker pane accepted as captain"
for fault in split-window set-option; do
  FM_SHIM_FAIL=$fault mk fm-b >/dev/null 2>&1 && fail "$fault failure reported success"
  assert_layout 1
  [ "$(pane_count)" = 2 ] || fail "$fault failure left an orphan pane"
done
mk fm-b >/dev/null || fail "create after failures failed (lock not released?)"
assert_layout 2
tmux kill-pane -t "$CAP"
mk fm-c >/dev/null 2>&1 && fail "created a layout after the captain was closed"
[ "$(tmux list-panes -t s:main -F x | wc -l | tr -d ' ')" = 2 ] || fail "captain loss changed panes"
pass "failure: bad captain, split, and tag failures leave no orphan"

fresh_server 14
mk fm-a >/dev/null || fail "small window worker 1"
mk fm-b >/dev/null || fail "small window worker 2"
if out=$(mk fm-c 2>&1); then fail "third worker fit in 14 rows"; fi
case "$out" in *"no room"*) ;; *) fail "unclear no-room error: $out" ;; esac
[ "$(pane_count):$(window_count)" = "3:1" ] || fail "no-room refusal changed the layout"
pass "capacity: refuses below the minimum height without opening a window"

fresh_server
foreign=$(tmux split-window -d -v -t "$CAP" -P -F '#{pane_id}')
mk fm-a >/dev/null || fail "create beside a user pane"
mk fm-b >/dev/null || fail "second create beside a user pane"
[ "$(pane_field "$foreign" pane_left)" = 0 ] || fail "user pane moved"
[ "$(pane_field "$CAP" pane_top)" = 0 ] || fail "captain moved"
for h in s:fm-a s:fm-b; do
  [ "$(pane_field "$(fm_tmux_resolve_target "$h")" pane_left)" -gt "$(pane_field "$CAP" pane_width)" ] \
    || fail "$h is not right of the captain"
done
pass "layout: the user's own panes are not rearranged"

# --- concurrency --------------------------------------------------------------

fresh_server
pids=()
for n in 1 2 3 4; do mk "fm-c$n" > "$LAB/c$n.out" 2>&1 & pids+=($!); done
for pid in "${pids[@]}"; do wait "$pid" || fail "concurrent create failed: $(cat "$LAB"/c*.out)"; done
assert_layout 4
for n in 1 2 3 4; do
  [ "$(fm_tmux_resolve_target "s:fm-c$n")" = "$(cat "$LAB/c$n.out")" ] || fail "concurrent id mismatch $n"
done
pids=()
wins=0
for n in 1 2; do mk fm-same >/dev/null 2>&1 & pids+=($!); done
for pid in "${pids[@]}"; do wait "$pid" && wins=$((wins + 1)); done
[ "$wins" = 1 ] || fail "concurrent same-id creates succeeded $wins times"
assert_layout 5
pass "concurrency: parallel dispatch keeps one column and never duplicates"

# --- server restart reuses pane ids -------------------------------------------

fresh_server
old=$(mk fm-old) || fail "create failed"
fresh_server
tmux split-window -d -h -t "$CAP"
tmux list-panes -a -F '#{pane_id}' | grep -qx "$old" || fail "fixture did not reuse $old"
[ "$(fm_backend_agent_state tmux s:fm-old)" = missing ] || fail "reused pane id adopted"
fm_backend_kill tmux s:fm-old || fail "kill of a pre-restart endpoint failed"
[ "$(pane_count)" = 2 ] || fail "kill removed a pane that reused the id"
pass "recovery: a reused pane id without the tag is never adopted"

# --- real spawn and teardown --------------------------------------------------

fresh_server
HOMEDIR="$LAB/home"
fm_test_spawn_home "$HOMEDIR" claude
mkdir -p "$HOMEDIR/user-home"
for id in e2e-a e2e-b e2e-dirty e2e-win; do
  fm_test_spawn_brief "$HOMEDIR" "$id"
  fm_git_worktree "$LAB/proj-$id" "$LAB/wts/fm-$id" "wt-$id"
done
TMUX_VALUE="$(tmux display-message -p -t "$CAP" '#{socket_path},#{pid},#{session_id}' | tr -d '$')"

in_home() {  # <script> [args...]
  FM_ROOT_OVERRIDE='' FM_HOME="$HOMEDIR" HOME="$HOMEDIR/user-home" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$HOMEDIR/state" FM_DATA_OVERRIDE="$HOMEDIR/data" \
    FM_PROJECTS_OVERRIDE="$HOMEDIR/projects" FM_CONFIG_OVERRIDE="$HOMEDIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_BACKEND=tmux TMUX="$TMUX_VALUE" TMUX_PANE="$CAP" \
    "$@" 2>&1
}
spawn() { in_home "$ROOT/bin/fm-spawn.sh" "$1" "$LAB/proj-$1" 'sleep 600 # raw' --scout; }

printf 'panes\n' > "$HOMEDIR/config/tmux-layout"
if out=$(spawn e2e-a); then fail "spawn accepted an invalid layout"; fi
case "$out" in *"invalid tmux layout"*) ;; *) fail "spawn error unclear: $out" ;; esac
[ "$(pane_count):$(window_count)" = "1:1" ] || fail "invalid config still created an endpoint"

printf 'captain-workers\n' > "$HOMEDIR/config/tmux-layout"
for id in e2e-a e2e-b; do
  out=$(spawn "$id") || fail "spawn $id failed: $out"
done
assert_layout 2
[ "$(window_count)" = 1 ] || fail "spawn created a window"
meta="$HOMEDIR/state/e2e-a.meta"
assert_grep "window=s:fm-e2e-a" "$meta" "window= handle changed"
assert_grep "tmux_layout=captain-workers" "$meta" "layout not recorded"
assert_grep "tmux_window_id=$(pane_field "$CAP" window_id)" "$meta" "window id not recorded"
assert_grep "tmux_pane_id=$(fm_tmux_resolve_target s:fm-e2e-a)" "$meta" "pane id not recorded"
assert_grep "worktree=$LAB/wts/fm-e2e-a" "$meta" "wrong worktree"
assert_no_grep "backend=" "$meta" "tmux meta gained backend="
fm_backend_validate_task_endpoint "$meta" e2e-a || fail "endpoint validation rejected pane meta"
pass "spawn: two real workers split the captain's window and record their panes"

# Stop the agent, then relaunch it into the same pane.
printf '#!/usr/bin/env bash\nexec sleep 600\n' > "$LAB/shim/claude"
chmod +x "$LAB/shim/claude"
pane_before=$(fm_tmux_resolve_target s:fm-e2e-a)
fm_backend_tmux_send_key s:fm-e2e-a C-c || fail "could not stop the worker"
for _ in $(seq 1 60); do
  [ "$(fm_backend_agent_state tmux s:fm-e2e-a)" = dead ] && break
  sleep 0.1
done
out=$(in_home "$ROOT/bin/fm-spawn.sh" e2e-a --relaunch --harness claude) || fail "relaunch failed: $out"
[ "$(fm_tmux_resolve_target s:fm-e2e-a)" = "$pane_before" ] || fail "relaunch moved the pane"
assert_layout 2
for line in tmux_layout=captain-workers "tmux_pane_id=$pane_before" \
  "tmux_window_id=$(pane_field "$CAP" window_id)" window=s:fm-e2e-a; do
  [ "$(grep -cx "$line" "$meta")" = 1 ] || fail "relaunch meta lost or duplicated $line"
done
pass "relaunch: the replacement agent reuses the pane and keeps one pane record"

printf 'dirty\n' > "$LAB/wts/fm-e2e-dirty/untracked-leftover"
if out=$(spawn e2e-dirty); then fail "spawn of a dirty slot succeeded: $out"; fi
assert_absent "$HOMEDIR/state/e2e-dirty.meta" "failed spawn left a record"
fm_backend_target_exists tmux s:fm-e2e-dirty && fail "failed spawn left an orphan pane: $out"
assert_layout 2
pass "spawn: a failure before launch closes the pane it opened"

out=$(in_home "$ROOT/bin/fm-teardown.sh" e2e-a --force) || fail "teardown failed: $out"
assert_absent "$meta" "teardown kept the record"
assert_layout 1
fm_backend_target_exists tmux s:fm-e2e-b || fail "teardown removed the sibling"
pass "teardown: a real teardown removes only its own worker pane"

# A real --secondmate spawn stays a window even with the pane layout selected.
sm="$LAB/sm-home"
mkdir -p "$sm/bin" "$sm/data"
printf '# Firstmate\n' > "$sm/AGENTS.md"
printf 'e2e-sm\n' > "$sm/.fm-secondmate-home"
printf 'charter for e2e-sm\n' > "$sm/data/charter.md"
printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
git -C "$sm" init -q -b main
fm_test_spawn_brief "$HOMEDIR" e2e-sm
SM_SPAWNED=1
out=$(in_home "$ROOT/bin/fm-spawn.sh" e2e-sm "$sm" 'sleep 600 # raw' --secondmate) \
  || fail "secondmate spawn failed: $out"
[ "$(window_count)" = 2 ] || fail "secondmate did not get its own window"
assert_layout 1
assert_no_grep "tmux_" "$HOMEDIR/state/e2e-sm.meta" "secondmate recorded a pane layout"
[ "$(fm_backend_tmux_layout "$sm/config")" = captain-workers ] || fail "spawned secondmate did not inherit"
tmux kill-window -t s:=fm-e2e-sm
rm "$HOMEDIR/state/e2e-sm.meta"
pass "secondmate: a real spawn opens a window and its home inherits the layout"

rm "$HOMEDIR/config/tmux-layout"
out=$(spawn e2e-win) || fail "windows-mode spawn failed: $out"
[ "$(window_count)" = 2 ] || fail "windows mode did not create a window"
assert_layout 1
assert_no_grep "tmux_" "$HOMEDIR/state/e2e-win.meta" "windows meta gained tmux keys"
out=$(in_home "$ROOT/bin/fm-teardown.sh" e2e-b --force) || fail "pane teardown after mode change: $out"
out=$(in_home "$ROOT/bin/fm-teardown.sh" e2e-win --force) || fail "window teardown failed: $out"
[ "$(pane_count):$(window_count)" = "1:1" ] || fail "teardown left an endpoint"
pass "compatibility: windows mode is unchanged and a mode change keeps live tasks addressable"

# --- inheritance --------------------------------------------------------------

# shellcheck source=bin/fm-config-inherit-lib.sh
. "$ROOT/bin/fm-config-inherit-lib.sh"
fm_config_inherit_items | grep -qx config/tmux-layout || fail "tmux-layout is not inherited"
mkdir -p "$LAB/primary-config" "$LAB/mate/config"
printf 'captain-workers\n' > "$LAB/primary-config/tmux-layout"
FM_INHERITABLE_CONFIG=tmux-layout propagate_inheritable_config "$LAB/primary-config" "$LAB/mate/config" \
  >/dev/null || fail "propagation failed"
[ "$(fm_backend_tmux_layout "$LAB/mate/config")" = captain-workers ] || fail "mate did not inherit"
pass "secondmate: a mate home inherits the layout"

# A second mate runs in its own window, whose single pane anchors its workers.
fresh_server
mate_pane=$(tmux new-window -d -t s: -n fm-mate1 -P -F '#{pane_id}')
child=$(fm_backend_tmux_create_pane s fm-child "$LAB" "$mate_pane") || fail "mate worker failed"
[ "$(pane_field "$child" window_id)" = "$(pane_field "$mate_pane" window_id)" ] || fail "mate worker left its window"
[ "$(pane_field "$child" pane_left)" -gt "$(pane_field "$mate_pane" pane_left)" ] || fail "mate worker not on the right"
[ "$(pane_count)" = 1 ] || fail "mate worker touched the primary window"
pass "secondmate: its workers split inside its own window"
