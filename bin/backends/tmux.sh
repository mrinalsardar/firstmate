#!/usr/bin/env bash
# bin/backends/tmux.sh - the tmux session-provider adapter.
#
# Reference backend (AGENTS.md section 8; data/fm-backend-design-d7). P1 moves
# the tmux command sequences that fm-send.sh, fm-peek.sh, fm-watch.sh,
# fm-spawn.sh, and fm-teardown.sh already ran inline into named functions
# here, running the EXACT same commands in the EXACT same order, so the
# default (tmux, `backend=` absent) path stays byte-identical. Sourced only
# through bin/fm-backend.sh's fm_backend_source, never directly.
#
# Worktree acquisition (running `treehouse get` inside the pane, and polling
# its cwd) is unchanged by this extraction: P1 scopes only the session
# provider, not the worktree provider, so fm-spawn.sh still drives that part
# inline with these same send/current-path primitives.
#
# The verified composer/busy-detection and verify-and-retry-submit primitives
# already live in bin/fm-tmux-lib.sh, shared with the away-mode daemon
# (bin/fm-supervise-daemon.sh); this adapter sources that file and re-exports
# its submit core under the backend's naming convention rather than
# duplicating it, so the two consumers cannot drift apart.
# shellcheck source=bin/fm-tmux-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-tmux-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-agent-process-lib.sh"

# fm_backend_tmux_resolve_bare_selector: the live-window-listing fallback for a
# selector that is neither an explicit target nor a task selector routed
# through meta - an ad hoc window name with no recorded task. Mirrors the
# `tmux list-windows -a ... | grep` pipeline that used to live inline in
# fm-send.sh's and fm-peek.sh's own (until now duplicated) resolve().
fm_backend_tmux_resolve_bare_selector() {  # <name>
  local name=$1
  tmux list-windows -a -F '#{session_name}:#{window_name}' | grep -m1 ":$name\$" \
    || { echo "error: no window named $name" >&2; return 1; }
}

# fm_backend_tmux_capture: bounded plain-text pane capture. Mirrors
# fm-peek.sh's and fm-watch.sh's `tmux capture-pane -p -t "$T" -S -"$N"`.
fm_backend_tmux_capture() {  # <target> <lines>
  local target
  target=$(fm_tmux_target "$1") || return 1
  tmux capture-pane -p -t "$target" -S -"$2"
}

# fm_backend_tmux_visible_capture: the visible viewport only. `-S -0` starts at
# the first line of the pane rather than in its history, so nothing scrolled out
# of view can appear in the result - the guarantee a trust-dialog predicate
# needs, which the scrollback-bounded capture above cannot give.
fm_backend_tmux_visible_capture() {  # <target>
  local target
  target=$(fm_tmux_target "$1") || return 1
  tmux capture-pane -p -t "$target" -S -0
}

# fm_backend_tmux_send_key: one named key. Tmux can prefix-match a gone target
# to a live neighbor, so require exact membership before sending the key.
fm_backend_tmux_send_key() {  # <target> <key>
  local target
  fm_backend_tmux_target_exists "$1" || return 1
  target=$(fm_tmux_target "$1") || return 1
  tmux send-keys -t "$target" "$2"
}

# fm_backend_tmux_send_text_submit: type <text> into <target> once, then
# submit with Enter, retried (Enter only, never retyped) until the composer
# clears. Re-exports fm_tmux_submit_core (bin/fm-tmux-lib.sh) verbatim; see
# that file for the composer-verification contract and echoed verdicts.
fm_backend_tmux_send_text_submit() {  # <target> <text> <retries> <enter-sleep> <settle>
  fm_tmux_submit_core "$@"
}

# fm_backend_tmux_own_session: print the name of the tmux session this process
# was started in. An untargeted display-message picks the most recently used
# member of a session group, and so does a pane target, so an external client
# attached through a grouped session (`new-session -t <session>`) would be
# named instead. The third field of $TMUX is the id of the session the pane was
# created in, which stays unambiguous across the group; fall back to the
# untargeted lookup when it is absent, malformed, or stale (tmux answers a
# killed session's id with empty output and exit 0).
fm_backend_tmux_own_session() {
  local sid=${TMUX##*,} name=
  case "$sid" in
  ''|*[!0-9]*) ;;
  *) name=$(tmux display-message -p -t "\$$sid" '#S' 2>/dev/null) ;;
  esac
  if [ -n "$name" ]; then
    printf '%s\n' "$name"
  else
    tmux display-message -p '#S'
  fi
}

# fm_backend_tmux_container_ensure: reuse the current tmux session when
# firstmate itself runs inside tmux, else ensure a dedicated detached
# "firstmate" session exists. Mirrors fm-spawn.sh's container-ensure block;
# prints the resolved session name.
fm_backend_tmux_container_ensure() {
  if [ -n "${TMUX:-}" ]; then
    fm_backend_tmux_own_session
  else
    tmux has-session -t firstmate 2>/dev/null || tmux new-session -d -s firstmate
    printf 'firstmate'
  fi
}

# fm_backend_tmux_create_task: create the task's window in <proj-abs>,
# refusing an existing <window-name> in <session>. Mirrors fm-spawn.sh's
# duplicate-check-then-new-window sequence, including the exact error text
# (session:window, matching how fm-spawn.sh composed its own $T). Prints the
# created window's stable window id on stdout for the caller to target.
#
# Robustness (fm-spawn tmux window handling under a non-default captain config):
#   - Capture a STABLE window id with -P -F '#{window_id}', and let tmux append
#     at the next free index by targeting the session with a trailing colon
#     ("$ses:"), so a non-default base-index (e.g. base-index 1) cannot collide.
#   - PIN the window name by disabling automatic-rename and allow-rename on the
#     new window: the captain's tmux may rename the window away from fm-<id> once
#     treehouse cd's into the worktree, which would break name-based targeting.
# The returned window id lets callers target the window even if its name is ever
# lost, so worktree discovery cannot fall back to the active client's window.
fm_backend_tmux_create_task() {  # <session> <window-name> <proj-abs> -> prints window id
  local ses=$1 wname=$2 proj_abs=$3 wid
  if tmux list-windows -t "$ses" -F '#{window_name}' | grep -qx "$wname"; then
    echo "error: window $ses:$wname already exists" >&2
    return 1
  fi
  wid=$(tmux new-window -dP -F '#{window_id}' -t "$ses:" -n "$wname" -c "$proj_abs") || return 1
  tmux set-window-option -t "$wid" automatic-rename off 2>/dev/null || true
  tmux set-window-option -t "$wid" allow-rename off 2>/dev/null || true
  printf '%s\n' "$wid"
}

# --- captain-workers pane layout --------------------------------------------
#
# The optional `captain-workers` layout (docs/configuration.md "tmux layout"
# owns the config contract) puts each worker in a pane of the launching mate's
# own window: the mate keeps the left side, and workers stack in one column to
# its right. Panes are placed by explicit splits and height resizes. tmux's
# `main-vertical` preset is not used, because it picks its main pane by pane
# order rather than identity and rearranges unrelated panes.

FM_BACKEND_TMUX_MIN_WORKER_ROWS=5

# fm_backend_tmux_layout: print the layout <config-dir> selects. An absent file
# is `windows`; any other content than one of the two values is an error.
fm_backend_tmux_layout() {  # <config-dir>
  local file=$1/tmux-layout value
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    printf 'windows'
    return 0
  fi
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    echo "error: $file must be a readable regular file containing 'windows' or 'captain-workers'" >&2
    return 1
  fi
  value=$(cat "$file") || return 1
  value=${value#"${value%%[![:space:]]*}"}
  value=${value%"${value##*[![:space:]]}"}
  case "$value" in
    windows|captain-workers) printf '%s' "$value" ;;
    *)
      echo "error: invalid tmux layout '$value' in $file; expected 'windows' or 'captain-workers'" >&2
      return 1
      ;;
  esac
}

# The lock serializes only layout changes: pane creation and pane close.
# Callers that create a pane must have sourced bin/fm-wake-lib.sh.
fm_backend_tmux_layout_lock_path() {
  printf '%s/.tmux-layout.lock' "${STATE:-${FM_STATE_OVERRIDE:-${FM_HOME:-.}/state}}"
}

# One row per pane of <window-or-pane-target>:
# pane|left|top|height|tag
fm_backend_tmux_window_panes() {  # <target>
  tmux list-panes -t "$1" \
    -F '#{pane_id}|#{pane_left}|#{pane_top}|#{pane_height}|#{@fm_endpoint}' 2>/dev/null
}

# fm_backend_tmux_equalize_column: give every worker pane in the column at
# <left> of <window-id> the same height. Only heights of tagged panes are set,
# so widths and the captain are never touched. Best effort: an uneven column is
# cosmetic and the next layout change retries.
fm_backend_tmux_equalize_column() {  # <window-id> <left>
  local rows column count total each pane
  rows=$(fm_backend_tmux_window_panes "$1") || return 0
  column=$(printf '%s\n' "$rows" | awk -F'|' -v left="$2" '$2 == left && $5 != ""' | sort -t'|' -k3,3n)
  count=$(printf '%s\n' "$column" | grep -c '^%' || true)
  [ "$count" -gt 1 ] || return 0
  total=$(printf '%s\n' "$column" | awk -F'|' '{ sum += $4 } END { print sum }')
  each=$((total / count))
  # The last pane takes the remainder.
  printf '%s\n' "$column" | sed '$d' | while IFS='|' read -r pane _; do
    tmux resize-pane -t "$pane" -y "$each" >/dev/null 2>&1 || true
  done
}

# fm_backend_tmux_create_pane_locked: one creation attempt, under the lock.
# Returns 75 when the split itself failed, so the caller may re-read and retry.
fm_backend_tmux_create_pane_locked() {  # <session> <window-name> <proj-abs> <captain-pane>
  local ses=$1 wname=$2 proj_abs=$3 captain=$4
  local inventory pane tag row_session window found=0 window_id row_window_id captain_left rows
  local anchor_row anchor anchor_left count rows_total split_error status=0
  inventory=$(tmux list-panes -a \
    -F '#{pane_id}|#{@fm_endpoint}|#{session_name}|#{window_id}|#{window_name}') || {
    echo "error: tmux panes could not be read; refusing to change the layout" >&2
    return 1
  }
  window_id=
  while IFS='|' read -r pane tag row_session row_window_id window; do
    [ "$row_session" = "$ses" ] || continue
    if [ "$tag" = "$wname" ] || [ "$window" = "$wname" ]; then
      echo "error: window $ses:$wname already exists" >&2
      return 1
    fi
    [ "$pane" = "$captain" ] || continue
    if [ -n "$tag" ]; then
      echo "error: pane $captain is the worker pane $tag, so it cannot anchor a captain-workers layout" >&2
      return 1
    fi
    found=1
    window_id=$row_window_id
  done <<EOF
$inventory
EOF
  if [ "$found" -ne 1 ]; then
    echo "error: captain pane $captain is not in tmux session $ses; refusing to build a worker layout anywhere else" >&2
    return 1
  fi
  rows=$(fm_backend_tmux_window_panes "$window_id") || return 1
  captain_left=$(printf '%s\n' "$rows" | awk -F'|' -v id="$captain" '$1 == id { print $2 }')
  [ -n "$captain_left" ] || {
    echo "error: captain pane $captain disappeared; refusing to change the layout" >&2
    return 1
  }
  # The bottom-most worker right of the captain anchors the column.
  anchor_row=$(printf '%s\n' "$rows" \
    | awk -F'|' -v left="$captain_left" '$5 != "" && $2 + 0 > left + 0' \
    | sort -t'|' -k3,3n | tail -1)
  if [ -z "$anchor_row" ]; then
    exec 3>&1
    split_error=$(tmux split-window -d -h -t "$captain" -l 50% -c "$proj_abs" \
      -P -F '#{pane_id}' 2>&1 >&3) || status=$?
    exec 3>&-
  else
    anchor=${anchor_row%%|*}
    anchor_left=$(printf '%s' "$anchor_row" | cut -d'|' -f2)
    count=$(printf '%s\n' "$rows" | awk -F'|' -v left="$anchor_left" '$5 != "" && $2 == left' | grep -c .)
    rows_total=$(printf '%s\n' "$rows" \
      | awk -F'|' -v left="$anchor_left" '$5 != "" && $2 == left { sum += $4 } END { print sum }')
    # The column holds the current heights and their borders; one more pane
    # costs one more border.
    if [ $(((rows_total - 1) / (count + 1))) -lt "$FM_BACKEND_TMUX_MIN_WORKER_ROWS" ]; then
      echo "error: no room for another worker pane: $((count + 1)) workers would each get fewer than $FM_BACKEND_TMUX_MIN_WORKER_ROWS rows; enlarge the window or finish a worker first" >&2
      return 1
    fi
    # A manually closed worker can leave the bottom pane too small to split.
    fm_backend_tmux_equalize_column "$window_id" "$anchor_left"
    exec 3>&1
    split_error=$(tmux split-window -d -v -t "$anchor" -c "$proj_abs" \
      -P -F '#{pane_id}' 2>&1 >&3) || status=$?
    exec 3>&-
  fi
  if [ "$status" -ne 0 ]; then
    echo "error: tmux could not split a worker pane for $wname: $split_error" >&2
    return 75
  fi
  return 0
}

# fm_backend_tmux_create_pane: create and tag <window-name>'s worker pane beside
# <captain-pane>, refusing a duplicate. Prints the new pane id. A pane that
# cannot be tagged is closed again, so no unaddressable pane is left behind.
fm_backend_tmux_create_pane() {  # <session> <window-name> <proj-abs> <captain-pane> -> prints pane id
  local ses=$1 wname=$2 proj_abs=$3 captain=$4
  local lock created status=0 attempt placement
  if [ -z "$captain" ]; then
    echo "error: the captain-workers tmux layout needs firstmate to run inside a tmux pane (TMUX_PANE is unset)" >&2
    return 1
  fi
  command -v fm_lock_acquire_wait_max >/dev/null 2>&1 || {
    echo "error: tmux layout lock helpers are not loaded" >&2
    return 1
  }
  lock=$(fm_backend_tmux_layout_lock_path)
  fm_lock_acquire_wait_max "$lock" 30 || {
    echo "error: could not take the tmux layout lock $lock" >&2
    return 1
  }
  for attempt in 1 2; do
    status=0
    created=$(fm_backend_tmux_create_pane_locked "$ses" "$wname" "$proj_abs" "$captain") || status=$?
    [ "$status" -eq 75 ] && [ "$attempt" -eq 1 ] || break
  done
  if [ "$status" -ne 0 ]; then
    fm_lock_release "$lock"
    return 1
  fi
  case "$created" in
    %[0-9]*) ;;
    *)
      fm_lock_release "$lock"
      echo "error: tmux did not return a pane id for $wname" >&2
      return 1
      ;;
  esac
  if ! tmux set-option -p -t "$created" @fm_endpoint "$wname"; then
    tmux kill-pane -t "$created" 2>/dev/null || true
    fm_lock_release "$lock"
    echo "error: could not tag worker pane $created for $wname; the pane was closed" >&2
    return 1
  fi
  placement=$(tmux display-message -p -t "$created" '#{window_id}|#{pane_left}' 2>/dev/null) || placement=
  [ -z "$placement" ] || fm_backend_tmux_equalize_column "${placement%%|*}" "${placement#*|}"
  fm_lock_release "$lock"
  printf '%s\n' "$created"
}

# fm_backend_tmux_kill_pane: close one tagged worker pane and prove it gone.
# Only the pane that resolved from the task's tag reaches here, so the captain
# and sibling workers are never targets.
fm_backend_tmux_kill_pane() {  # <pane-id> <handle>
  local pane=$1 handle=$2 lock='' placement after status=0
  # The close is safe without the lock, so a caller without the lock helpers,
  # or a long-held lock, delays no cleanup.
  if command -v fm_lock_acquire_wait_max >/dev/null 2>&1; then
    lock=$(fm_backend_tmux_layout_lock_path)
    fm_lock_acquire_wait_max "$lock" 30 || lock=
  fi
  placement=$(tmux display-message -p -t "$pane" '#{window_id}|#{pane_left}' 2>/dev/null) || placement=
  tmux kill-pane -t "$pane" 2>/dev/null || true
  after=$(fm_tmux_resolve_target "$handle") || status=$?
  case "$status:$after" in
    0:%*)
      echo "error: tmux pane $pane for $handle is still present after its close" >&2
      status=1
      ;;
    2:*)
      echo "error: tmux panes could not be read after closing $handle, so whether it survived is unknown" >&2
      status=1
      ;;
    3:*)
      echo "error: tmux panes are still tagged for $handle after its close" >&2
      status=1
      ;;
    *)
      status=0
      case "$placement" in
        @*'|'*) fm_backend_tmux_equalize_column "${placement%%|*}" "${placement#*|}" ;;
      esac
      ;;
  esac
  [ -z "$lock" ] || fm_lock_release "$lock"
  return "$status"
}

# fm_backend_tmux_current_path: the live pane's current working directory, or
# empty on any tmux error. Mirrors fm-spawn.sh's worktree-discovery poll:
# `tmux display-message -p -t "$T" '#{pane_current_path}'`.
fm_backend_tmux_current_path() {  # <target>
  local target
  target=$(fm_tmux_target "$1" 2>/dev/null) || return 1
  tmux display-message -p -t "$target" '#{pane_current_path}' 2>/dev/null
}

# fm_backend_tmux_send_text_line: send one line of TEXT then Enter, with no
# composer verification - used for the fixed spawn-time commands
# (`treehouse get`, the GOTMPDIR export) that already ran this exact sequence
# inline in fm-spawn.sh. Mirrors `tmux send-keys -t "$T" "<text>" Enter`.
fm_backend_tmux_send_text_line() {  # <target> <text>
  local target
  target=$(fm_tmux_target "$1") || return 1
  tmux send-keys -t "$target" "$2" Enter
}

# fm_backend_tmux_send_literal: send TEXT as literal bytes with no
# submission - the caller sends Enter separately (fm-spawn.sh's launch-command
# send pauses between the literal send and Enter for the harness to settle).
# Mirrors `tmux send-keys -t "$T" -l "<text>"`.
fm_backend_tmux_send_literal() {  # <target> <text>
  local target
  target=$(fm_tmux_target "$1") || return 1
  tmux send-keys -t "$target" -l "$2"
}

# fm_backend_tmux_window_inventory: <session-target>'s window names, one per
# line on stdout, together with a verdict on the READ ITSELF, which is what
# every caller that must not guess depends on:
#   0 - the inventory was read; its lines are that session's windows.
#   2 - tmux answered definitively that the session, or its whole server, is
#       absent, so no window of that session exists.
#   1 - the read could not be made at all, and proves nothing either way. A
#       transient tmux problem, or a tmux that is not even on PATH, must never
#       be read as an absent endpoint: that mistake launches a duplicate agent
#       for fm_backend_tmux_agent_state and reports a live window as closed for
#       fm_backend_tmux_kill.
# The target is passed through exactly as the caller means it, so a caller that
# requires the exact recorded session asks for `=session` and still gets the
# same classification.
fm_backend_tmux_window_inventory() {  # <session-target>
  local windows
  if windows=$(LC_ALL=C tmux list-windows -t "$1" -F '#{window_name}' 2>&1); then
    printf '%s\n' "$windows"
    return 0
  fi
  case "$windows" in
    *"can't find session:"*|*"no server running on "*|*"error connecting to "*" (No such file or directory)"|*"error connecting to "*" (Connection refused)")
      return 2
      ;;
  esac
  return 1
}

# Resolve one exact window selector in one exact session to its stable id.
# The shared dispatcher header owns the accepted target grammar.
fm_backend_tmux_window_id() {  # <session-name> <window-name|index|@id>
  local session=$1 selector=$2 rows window_id window_index window_name
  rows=$(LC_ALL=C tmux list-windows -t "=$session" \
    -F '#{window_id}|#{window_index}|#{window_name}' 2>/dev/null) || return 1
  while IFS='|' read -r window_id window_index window_name; do
    case "$selector" in
      @*) [ "$window_id" = "$selector" ] || continue ;;
      *[!0-9]*) [ "$window_name" = "$selector" ] || continue ;;
      *) [ "$window_index" = "$selector" ] || continue ;;
    esac
    printf '%s\n' "$window_id"
    return 0
  done <<EOF
$rows
EOF
  return 1
}

# Adapter-owned tmux endpoint membership. Every comparison is literal and
# session-scoped where the target names a session, so tmux never gets a chance
# to satisfy the predicate through its prefix, pattern, or active-window
# fallbacks.
fm_backend_tmux_target_exists() {  # <target>
  local target=${1:-} session selector windows base pane_index window_id
  [ -n "$target" ] || return 1
  local resolved status=0
  resolved=$(fm_tmux_resolve_target "$target") || status=$?
  case "$status" in
    2|3) return 1 ;;
  esac
  # A tagged pane is the endpoint; its live id is all the proof needed. Every
  # other outcome takes the exact membership checks below unchanged.
  [ "$status" -ne 0 ] || [ "$resolved" = "$target" ] || return 0
  case "$target" in
    %*)
      tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -Fqx -- "$target"
      ;;
    @*)
      tmux list-windows -a -F '#{window_id}' 2>/dev/null | grep -Fqx -- "$target"
      ;;
    *:*:*)
      return 1
      ;;
    *:*)
      session=${target%%:*}
      selector=${target#*:}
      case "$session" in =*) session=${session#=} ;; esac
      case "$selector" in =*) selector=${selector#=} ;; esac
      [ -n "$session" ] && [ -n "$selector" ] || return 1

      case "$selector" in
        @*) fm_backend_tmux_window_id "$session" "$selector" >/dev/null ; return ;;
        *[!0-9]*) ;;
        *) fm_backend_tmux_window_id "$session" "$selector" >/dev/null ; return ;;
      esac

      windows=$(fm_backend_tmux_window_inventory "=$session") || return 1
      if printf '%s\n' "$windows" | grep -Fqx -- "$selector"; then
        return 0
      fi

      case "$selector" in
        *.*)
          base=${selector%.*}
          pane_index=${selector##*.}
          [ -n "$base" ] && [ -n "$pane_index" ] || return 1
          case "$base" in *[!0-9]*) return 1 ;; esac
          case "$pane_index" in *[!0-9]*) return 1 ;; esac
          window_id=$(fm_backend_tmux_window_id "$session" "$base") || return 1
          tmux list-panes -t "$window_id" -F '#{pane_index}' 2>/dev/null \
            | grep -Fqx -- "$pane_index"
          ;;
        *) return 1 ;;
      esac
      ;;
    *)
      session=$target
      case "$session" in =*) session=${session#=} ;; esac
      [ -n "$session" ] || return 1
      tmux has-session -t "=$session" 2>/dev/null
      ;;
  esac
}

# fm_backend_tmux_kill: remove one explicitly named task window.
# Empty, omitted, and malformed targets return nonzero before invoking tmux so
# tmux can never interpret an empty target as the caller's current window.
#
# A close that did not succeed is resolved, never assumed: `kill-window` fails
# for the ordinary already-exited window exactly as it does for a window that
# is still there, so its status alone cannot tell a benign cleanup from a
# stranded endpoint. The re-read below settles which one happened, under the
# window's EXACT recorded identity (`=session` plus a whole-line name match -
# never a prefix, which would read a neighbor as this window's survivor).
# Only a read that actually happened can settle it, so the same classification
# fm_backend_tmux_agent_state uses applies here: a window still present is the
# kill failing to do its job, a definitively absent session or server is the
# silent success, and an inventory that could not be read refuses rather than
# calling a window it never saw closed. An already-gone window, and a whole
# server that is already gone, stay silent successes. Verified against real
# tmux 3.7c: killing a live window, re-killing the same gone window, and
# killing into a dead session all return 0 here
# (docs/verification/runtime-backends.md "Endpoint close").
fm_backend_tmux_kill() {  # <target>
  local target=${1:-} session window windows inventory_status
  case "$target" in
    *:*)
      session=${target%%:*}
      window=${target#*:}
      ;;
    *) return 1 ;;
  esac
  case "$session:$window" in
    :*|*:|*:*:*) return 1 ;;
  esac
  local resolved status=0
  resolved=$(fm_tmux_resolve_target "$session:$window") || status=$?
  case "$status" in
    2)
      echo "error: tmux panes could not be read before closing $session:$window, so its endpoint is unknown" >&2
      return 1
      ;;
    3)
      echo "error: more than one tmux pane is tagged for $session:$window; refusing to close any" >&2
      return 1
      ;;
  esac
  case "$resolved" in
    %*) fm_backend_tmux_kill_pane "$resolved" "$session:$window"; return ;;
  esac
  tmux kill-window -t "=$session:=$window" 2>/dev/null && return 0
  windows=$(fm_backend_tmux_window_inventory "=$session")
  inventory_status=$?
  if [ "$inventory_status" -eq 2 ]; then
    return 0
  fi
  if [ "$inventory_status" -ne 0 ]; then
    echo "error: tmux window $session:$window could not be read after its close, so whether it survived is unknown" >&2
    return 1
  fi
  printf '%s\n' "$windows" | grep -qxF -- "$window" || return 0
  echo "error: tmux window $session:$window is still present after its close" >&2
  return 1
}

# fm_backend_tmux_current_command: <target>'s live foreground process name -
# tmux's own `#{pane_current_command}`, already resolved from the pty's
# foreground process group (verified empirically with real tmux 3.6a: a
# harness invoked interactively stays the reported command even while it
# shells out to subcommands that do not take over the pty - e.g. `bash -c
# "sleep 30"` alone reports "sleep" because bash execs directly into it, but
# a persisting parent script running `sleep` as a child reports the PARENT's
# own name throughout; the value reverts to the shell's own name only once
# the foreground command actually exits). Empty on any tmux error.
fm_backend_tmux_current_command() {  # <target>
  local target
  target=$(fm_tmux_target "$1" 2>/dev/null) || return 1
  tmux display-message -p -t "$target" '#{pane_current_command}' 2>/dev/null
}

# The process-name classifier every liveness signal below feeds
# (fm_agent_process_classify_name) is owned by bin/fm-agent-process-lib.sh,
# shared with the Herdr adapter so both backends mean the same thing by
# `agent`, `shell`, and `other`.

# fm_backend_tmux_foreground_comms: the kernel-side names of every process in
# <target>'s pane tty foreground process group, one full value per line.
# Empty on any failure.
#
# This is the foreground-process-group half of the liveness probe, and it exists
# because `#{pane_current_command}` and `ps -o comm=` expose different name
# fields whose roles vary by platform. On macOS the tmux field can carry a
# harness-rewritten title (Claude Code 2.1.220 reports `2.1.220`) while `comm`
# retains executable identity; the portable Linux regression observes the
# reverse for its version-named executable. Reading both `comm` and argv[0]
# preserves an identifying install path without making either platform's field
# assignment load-bearing.
#
# Scoping to the foreground process group rather than to the pane's descendants
# is what keeps the probe honest in the other direction: a harness-named process
# left running in the background of an otherwise idle pane is deliberately NOT
# reported, so a genuinely agent-free pane still classifies `dead`. It also
# reports every member of a multi-process launcher (the Pi Launcher path runs a
# `pi-signed` wrapper and a `pi` engine in one group), so no launcher needs its
# own special case here.
#
# Like fm_backend_tmux_current_command this is a RAW pane read: tmux answers an
# absent target from the client's active window rather than failing, so callers
# must confirm exact window membership first, exactly as the classifier below
# does, or they will describe some other pane entirely.
fm_backend_tmux_foreground_comms() {  # <target>
  local target tty pid pgid tpgid comm
  target=$(fm_tmux_target "$1" 2>/dev/null) || return 0
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null \
    | while read -r pid pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        printf '%s\n' "$comm"
      done
}

# The foreground group's full command lines. Needed because a node-bundle
# harness carries its identity in argv[1] rather than in its command name or
# argv[0]; bin/fm-gemini-lib.sh owns what counts as evidence inside one.
fm_backend_tmux_foreground_args() {  # <target>
  local target tty pid pgid tpgid comm args
  target=$(fm_tmux_target "$1" 2>/dev/null) || return 0
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null \
    | while read -r pid pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        args=$(LC_ALL=C ps -p "$pid" -o args= 2>/dev/null) || continue
        [ -n "$args" ] && printf '%s\n' "$args"
      done
}

fm_backend_tmux_foreground_pids() {  # <target>
  local target tty pid pgid tpgid comm
  target=$(fm_tmux_target "$1" 2>/dev/null) || return 0
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null \
    | while read -r pid pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        printf '%s\n' "$pid"
      done
}

fm_backend_tmux_foreground_argv0s() {  # <target>
  local target tty pid pgid tpgid comm args argv0
  target=$(fm_tmux_target "$1" 2>/dev/null) || return 0
  tty=$(tmux display-message -p -t "$target" '#{pane_tty}' 2>/dev/null) || return 0
  [ -n "$tty" ] || return 0
  LC_ALL=C ps -t "${tty#/dev/}" -o pid=,pgid=,tpgid=,comm= 2>/dev/null \
    | while read -r pid pgid tpgid comm; do
        [ -n "$comm" ] || continue
        [ "$pgid" = "$tpgid" ] || continue
        args=$(LC_ALL=C ps -p "$pid" -o args= 2>/dev/null) || continue
        args=${args#"${args%%[![:space:]]*}"}
        argv0=${args%%[[:space:]]*}
        [ -n "$argv0" ] && printf '%s\n' "$argv0"
      done
}

# fm_backend_tmux_agent_state: recovery-grade harness-agent state for one
# recorded target. See bin/fm-backend.sh's fm_backend_agent_state for the
# shared state vocabulary and docs/tmux-backend.md "Agent liveness probe" for
# the empirical basis. Tmux silently falls back to the active window when a
# named target is absent, so the exact recorded window must appear in a
# successful session inventory before its foreground command can be trusted.
# An omitted window or a definitive missing-session/server response is
# `missing`; any other inventory or pane read failure is `unreadable`, so a
# transient tmux problem never licenses a duplicate.
# fm_backend_tmux_window_inventory above owns that read classification, shared
# with fm_backend_tmux_kill so both mean the same thing by an absent session.
#
# The verdict combines two independent name sources rather than trusting either
# alone. Either source naming a verified harness is enough for `alive`, because
# a false `dead` is the one outcome that can launch a duplicate agent onto a
# live worktree, while the foreground process group - when it is readable - is
# authoritative for the negative verdicts, since it is the only source that can
# distinguish a truly idle pane from a rewritten process title.
fm_backend_tmux_agent_state() {  # <target>
  local target=$1 comm session window windows inventory_status
  local foreground argv0s name pid fg_seen=0 fg_shell=0 fg_other=0
  case "$target" in
    *:*:*|'':*|*:'') printf 'unreadable'; return 0 ;;
    *:*) ;;
    *) printf 'unreadable'; return 0 ;;
  esac
  local resolved resolve_status=0
  resolved=$(fm_tmux_resolve_target "$target") || resolve_status=$?
  case "$resolve_status" in
    2) printf 'unreadable'; return 0 ;;
    3) printf 'ambiguous'; return 0 ;;
  esac
  case "$resolved" in
    %*)
      # A tagged pane is a positively present endpoint; probe it by its id.
      target=$resolved
      ;;
    *)
      session=${target%%:*}
      window=${target#*:}
      windows=$(fm_backend_tmux_window_inventory "$session")
      inventory_status=$?
      if [ "$inventory_status" -ne 0 ]; then
        if [ "$inventory_status" -eq 2 ]; then
          printf 'missing'
        else
          printf 'unreadable'
        fi
        return 0
      fi
      if ! printf '%s\n' "$windows" | grep -Fqx "$window"; then
        printf 'missing'
        return 0
      fi
      ;;
  esac

  foreground=$(fm_backend_tmux_foreground_comms "$target")
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    fg_seen=1
    case "$(fm_agent_process_classify_name "$name")" in
      agent) printf 'alive'; return 0 ;;
      shell) fg_shell=1 ;;
      *) fg_other=1 ;;
    esac
  done <<EOF
$foreground
EOF

  argv0s=$(fm_backend_tmux_foreground_argv0s "$target")
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ "$(fm_agent_process_classify_name '' "$name")" = agent ]; then
      printf 'alive'
      return 0
    fi
  done <<EOF
$argv0s
EOF

  # Preserve argv boundaries where the platform exposes them. This is needed
  # when a Gemini or Hermes script path contains whitespace, which flattened
  # ps output cannot represent unambiguously.
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    if fm_gemini_pid_is_gemini "$pid" || fm_hermes_process_matches '' "$pid"; then
      printf 'alive'
      return 0
    fi
  done <<EOF
$(fm_backend_tmux_foreground_pids "$target")
EOF

  # Fall back to flattened arguments on platforms without /proc. Positive
  # evidence only - a bare interpreter still reaches the negative verdicts.
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if fm_gemini_args_are_gemini "$name" || fm_hermes_process_matches "$name"; then
      printf 'alive'
      return 0
    fi
  done <<EOF
$(fm_backend_tmux_foreground_args "$target")
EOF

  comm=$(fm_backend_tmux_current_command "$target") || {
    printf 'unreadable'
    return 0
  }
  if [ "$(fm_agent_process_classify_name "$comm")" = agent ]; then
    printf 'alive'
    return 0
  fi

  # A readable foreground process group settles the negative verdicts: only a
  # group that is nothing but shells is confidently agent-free.
  if [ "$fg_seen" -eq 1 ]; then
    if [ "$fg_other" -eq 0 ] && [ "$fg_shell" -eq 1 ]; then
      printf 'dead'
    else
      printf 'ambiguous'
    fi
    return 0
  fi

  case "$comm" in
    '') printf 'unreadable'; return 0 ;;
  esac
  case "$(fm_agent_process_classify_name "$comm")" in
    shell) printf 'dead' ;;
    *) printf 'ambiguous' ;;
  esac
}

# Backward-compatible three-state view for callers that only need a yes/no
# agent verdict. The detailed state contract is owned by fm_backend_agent_state.
fm_backend_tmux_agent_alive() {  # <target>
  case "$(fm_backend_tmux_agent_state "$1")" in
    alive) printf 'alive' ;;
    dead|missing) printf 'dead' ;;
    *) printf 'unknown' ;;
  esac
}
