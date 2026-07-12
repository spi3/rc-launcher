#!/usr/bin/env bash
LC_ALL=C
export LC_ALL

run_tmux() {
  if [ -n "${RC_LAUNCH_TMUX_SOCKET:-}" ]; then
    set -- -S "$RC_LAUNCH_TMUX_SOCKET" "$@"
  fi
  command tmux "$@"
}
usage_error() { printf '%s\n' "$1" >&2; exit 2; }
warn() { printf 'warning: %s\n' "$1" >&2; }
resolve_executable() {
  command_name=$1
  [ "$(type -t "$command_name" 2>/dev/null)" = file ] || return 1
  command_path=$(command -v "$command_name" 2>/dev/null) || return 1
  [ -f "$command_path" ] && [ -x "$command_path" ] || return 1
  case "$command_path" in */*) command_parent=${command_path%/*} ;; *) command_parent=. ;; esac
  command_dir=$(cd -P -- "$command_parent" 2>/dev/null && pwd -P) || return 1
  printf '%s/%s\n' "$command_dir" "${command_path##*/}"
}
valid_tmux_id() {
  expected_prefix=$1
  candidate=$2
  case "$candidate" in "$expected_prefix"*) ;; *) return 1 ;; esac
  digits=${candidate#"$expected_prefix"}
  case "$digits" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}
session_state() {
  session_ids=$(run_tmux list-sessions -F '#{session_id}' 2>/dev/null) || return 2
  while IFS= read -r listed_id; do [ "$listed_id" = "$session_id" ] && return 0; done <<EOF
$session_ids
EOF
  return 1
}
pane_dead() {
  pane_ids=$(run_tmux list-panes -a -F '#{pane_id}' 2>/dev/null) || return 2
  [ "${1:-ordinary}" != final ] && [ "$SECONDS" -ge "$deadline" ] && return 3
  found=0
  while IFS= read -r listed_id; do [ "$listed_id" = "$pane_id" ] && found=1; done <<EOF
$pane_ids
EOF
  [ "$found" -eq 1 ] || return 0
  dead=$(run_tmux display-message -p -t "$pane_id" '#{pane_dead}' 2>/dev/null) || return 2
  [ "$dead" = 1 ] && return 0
  return 1
}
kill_created_session() { if ! run_tmux kill-session -t "$session_id"; then warn "could not kill session $session"; fi; }
reset_remain_on_exit() { if ! run_tmux set-option -w -t "$window_id" remain-on-exit off; then warn "could not disable remain-on-exit for session $session"; fi; }
# Trusting a directory is a user security decision.  Keep the session available
# for an interactive confirmation instead of sending an answer to Claude.
trust_prompt() {
  # A prompt in scrollback, or even elsewhere on a tall visible pane, is not
  # actionable.  The real Claude Code interstitial's ordered choice/footer
  # suffix must still occupy the terminal tail.
  printf '%s\n' "$1" | awk '
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      if (line != "") {
        before_previous = previous
        previous = last
        last = tolower(line)
      }
    }
    END {
      exit !(before_previous ~ /1[.] yes,? i trust this folder/ && previous ~ /2[.] no,? (exit|continue without these permissions)$/ && last ~ /^enter to confirm .* esc to cancel$/)
    }
  '
}
trust_blocked() {
  # An attachable-session exit must fail closed: retain the pane until the
  # user confirms trust or explicitly kills the session.
  printf "session %s is blocked on Claude Code's trust prompt; attach once to confirm trust with tmux attach -t %s, or pre-trust the directory; to stop it use tmux kill-session -t %s\n" "$session" "$session_target" "$session_target" >&2
  exit 5
}
launch_failed() {
  report_failure_evidence
  kill_created_session
  exit 4
}
report_failure_evidence() {
  if [ -n "$last_capture" ]; then printf 'session %s ended before a Remote Control URL appeared:\n%s\n' "$session" "$last_capture" >&2; else printf 'session %s ended before a Remote Control URL appeared:\nno pane output was captured\n' "$session" >&2; fi
}

if [ "${BASH_SOURCE[0]}" != "$0" ]; then return 0; fi
extract_url() {
  token=$(printf '%s\n' "$1" | awk '{ if (match($0, /https:\/\/claude\.ai\/[^[:space:]][^[:space:]]*/)) { print substr($0, RSTART, RLENGTH); exit } }')
  while [ -n "$token" ]; do
    last=${token:$(( ${#token} - 1 )):1}
    case "$last" in
      '.'|','|';'|':'|'!'|'?'|')'|'"'|"'"|']'|'}') token=${token%?} ;;
      *) break ;;
    esac
  done
  printf '%s\n' "$token"
}

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then usage_error 'usage: rc-launch.sh <dir> [name]'; fi
[ -n "$1" ] || usage_error 'target directory must not be empty'
if [ "$#" -eq 2 ] && [ -z "$2" ]; then usage_error 'remote-control name must not be empty'; fi
resolve_executable tmux >/dev/null || usage_error 'tmux must resolve to an executable file on PATH'
claude_exec=$(resolve_executable claude) || usage_error 'claude must resolve to an executable file on PATH'
env_exec=$(resolve_executable env) || usage_error 'env must resolve to an executable file on PATH'
[ -e "$1" ] || usage_error 'target directory does not exist'
[ -d "$1" ] || usage_error 'target path is not a directory'
resolved_dir=$(cd -P -- "$1" 2>/dev/null && pwd -P) || usage_error 'could not resolve target directory'
timeout=${RC_LAUNCH_TIMEOUT_SECS:-30}
if [ -n "${RC_LAUNCH_TIMEOUT_SECS:-}" ]; then
  case "$timeout" in *[!0-9]*|'') usage_error 'RC_LAUNCH_TIMEOUT_SECS must be a positive integer' ;; esac
  [ "$timeout" -ge 1 ] 2>/dev/null || usage_error 'RC_LAUNCH_TIMEOUT_SECS must be at least 1'
fi
if [ "$#" -eq 2 ]; then name_source=$2; elif [ "$resolved_dir" = / ]; then name_source=root; else name_source=${resolved_dir##*/}; fi
name=; leading=1; i=0
while [ "$i" -lt "${#name_source}" ]; do
  ch=${name_source:$i:1}
  case "$ch" in
    [A-Za-z0-9_]) name=$name$ch; leading=0 ;;
    -) if [ "$leading" -eq 1 ]; then name=${name}_; else name=$name-; fi ;;
    *) name=${name}_; leading=0 ;;
  esac
  i=$((i + 1))
done
session=rc-$name
session_target="=$session"
SECONDS=0
deadline=$timeout
# The launched tmux session stays in the server's process group.  Everything
# in this phase runs in a separate job-control group so a wedged tmux client
# cannot hold the launcher past its total budget.  This includes preflight:
# has-session, new-session, and the post-new-session collision recheck.
launch_phase() {
trap - INT TERM
last_capture=; deadline_url=; next_tick=0; setup_failed=0; trust_observed=0
if run_tmux has-session -t "$session_target" 2>/dev/null; then usage_error "session $session already exists; use tmux attach -t $session or tmux kill-session -t $session"; fi
if ! created_ids=$(run_tmux new-session -d -P -F '#{session_id} #{window_id} #{pane_id}' -s "$session" -c "$resolved_dir" -- "$env_exec" -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT "PATH=$PATH" "$claude_exec" --remote-control "$name" 2>&1); then
  if run_tmux has-session -t "$session_target" 2>/dev/null; then
    usage_error "session $session already exists; use tmux attach -t $session or tmux kill-session -t $session"
  fi
  [ -n "$created_ids" ] && printf '%s\n' "$created_ids" >&2
  printf 'failed to create session %s\n' "$session" >&2
  exit 4
fi
IFS=' ' read -r session_id window_id pane_id <<EOF
$created_ids
EOF
if ! valid_tmux_id '$' "$session_id" || ! valid_tmux_id @ "$window_id" || ! valid_tmux_id % "$pane_id"; then
  [ -n "$created_ids" ] && printf '%s\n' "$created_ids" >&2
  printf 'failed to validate created tmux identifiers; cleanup is unsafe\n' >&2
  exit 4
fi
# A slow creation RPC still owns the launch budget: no further setup RPC is
# allowed before the one final capture below.
if [ "$SECONDS" -lt "$deadline" ]; then
  if ! run_tmux set-option -w -t "$window_id" remain-on-exit on; then
    setup_failed=1
  fi
fi
if [ "$setup_failed" -eq 0 ] && [ "$SECONDS" -lt "$deadline" ]; then
  shown=$(run_tmux show-options -w -t "$window_id" remain-on-exit 2>/dev/null)
  [ "$shown" = 'remain-on-exit on' ] || setup_failed=1
fi
if [ "$setup_failed" -eq 1 ] && [ "$SECONDS" -lt "$deadline" ]; then
    if capture=$(run_tmux capture-pane -p -S - -J -t "$pane_id" 2>/dev/null); then last_capture=$capture; fi
    printf 'failed to enable remain-on-exit for session %s\n' "$session" >&2; report_failure_evidence; kill_created_session; exit 4
fi
while :; do
  now=$SECONDS
  [ "$now" -ge "$deadline" ] && break
  if [ "$now" -lt "$next_tick" ]; then sleep $((next_tick - now)); continue; fi
  next_tick=$((now + 1))
  trust_pending=0
  if capture=$(run_tmux capture-pane -p -S - -J -t "$pane_id" 2>/dev/null); then
    last_capture=$capture; url=$(extract_url "$capture")
    if [ -n "$url" ]; then
      if [ "$SECONDS" -lt "$deadline" ]; then
        # Keep TERM deferred across publication: a marker can never claim a
        # successful URL which was not written to stdout.
        trap '' INT TERM
        printf '%s\n' "$url"
        : >"$supervisor_dir/url_printed"
        trap - INT TERM
        reset_remain_on_exit
        : >"$supervisor_dir/cleanup_done"
        exit 0
      fi
      deadline_url=$url
    fi
    if [ -z "$url" ] && trust_prompt "$capture"; then
      trust_pending=1
      trust_observed=1
    fi
  fi
  [ "$SECONDS" -ge "$deadline" ] && break
  session_state; state=$?
  [ "$SECONDS" -ge "$deadline" ] && break
  pane_dead; pane_state=$?
  [ "$SECONDS" -ge "$deadline" ] && break
  if [ "$state" -eq 0 ] && [ "$pane_state" -eq 1 ]; then : >"$supervisor_dir/last_alive"; fi
  if [ "$trust_pending" -eq 1 ]; then
    # Scrollback can retain the prompt after Claude exits or the user answers
    # it.  Exit 5 needs a live pane and a fresh visible-screen prompt.
    if [ "$state" -ne 0 ] || [ "$pane_state" -ne 1 ]; then
      report_failure_evidence
      exit 4
    fi
    current_capture=$(run_tmux capture-pane -p -J -t "$pane_id" 2>/dev/null) || {
      report_failure_evidence
      exit 4
    }
    if trust_prompt "$current_capture"; then
      # Recheck after the fresh capture: Claude may exit while it is read.
      session_state; state=$?
      pane_dead; pane_state=$?
      if [ "$state" -eq 0 ] && [ "$pane_state" -eq 1 ]; then trust_blocked; fi
      report_failure_evidence
      exit 4
    fi
  fi
  if [ "$state" -eq 1 ] && [ "$pane_state" -ne 2 ]; then
    # A prompt was actionable earlier in this launch, but its pane is no
    # longer live.  Keep its retained evidence instead of cleaning it up.
    if [ "$trust_observed" -eq 1 ]; then report_failure_evidence; exit 4; fi
    launch_failed
  fi
  if [ "$state" -eq 0 ] && [ "$pane_state" -eq 0 ]; then
    if [ "$trust_observed" -eq 1 ]; then report_failure_evidence; exit 4; fi
    launch_failed
  fi
  if [ "$state" -eq 2 ] || [ "$pane_state" -eq 2 ]; then
    report_failure_evidence
    exit 4
  fi
done
# Final capture: the only post-deadline attempt eligible to return a URL.
final_url=
if capture=$(run_tmux capture-pane -p -S - -J -t "$pane_id" 2>/dev/null); then
  last_capture=$capture; final_url=$(extract_url "$capture")
fi
if [ "$setup_failed" -eq 1 ]; then
  printf 'failed to enable remain-on-exit for session %s\n' "$session" >&2
  report_failure_evidence
  kill_created_session
  exit 4
fi
session_state; state=$?
pane_dead final; pane_state=$?
# Only a current live-pane result authorizes remain-on-exit reset.  A URL
# still wins, but unknown/dead paths intentionally leave retained evidence.
if [ -n "$final_url" ] || [ -n "$deadline_url" ]; then
  trap '' INT TERM
  if [ -n "$final_url" ]; then printf '%s\n' "$final_url"; else printf '%s\n' "$deadline_url"; fi
  : >"$supervisor_dir/url_printed"
  trap - INT TERM
  # A retained window is safe to reset once both identities were confirmed,
  # whether Claude is still live or has already exited.
  if [ "$state" -eq 0 ] && { [ "$pane_state" -eq 0 ] || [ "$pane_state" -eq 1 ]; }; then reset_remain_on_exit; : >"$supervisor_dir/cleanup_done"; fi
  exit 0
fi
if trust_prompt "$last_capture"; then
  trust_observed=1
  # Do not mistake retained scrollback for a currently actionable prompt.
  if [ "$state" -ne 0 ] || [ "$pane_state" -ne 1 ]; then
    report_failure_evidence
    exit 4
  fi
  current_capture=$(run_tmux capture-pane -p -J -t "$pane_id" 2>/dev/null) || {
    report_failure_evidence
    exit 4
  }
  if trust_prompt "$current_capture"; then
    session_state; state=$?
    pane_dead final; pane_state=$?
    if [ "$state" -eq 0 ] && [ "$pane_state" -eq 1 ]; then trust_blocked; fi
    report_failure_evidence
    exit 4
  fi
fi
if [ "$trust_observed" -eq 1 ] && { [ "$state" -ne 0 ] || [ "$pane_state" -ne 1 ]; }; then
  report_failure_evidence
  exit 4
fi
if [ "$state" -eq 0 ] && [ "$pane_state" -eq 1 ]; then
  reset_remain_on_exit
  printf 'session %s is still running without a Remote Control URL; use tmux attach -t %s or tmux kill-session -t %s\n' "$session" "$session" "$session" >&2
  exit 3
fi
if [ "$state" -eq 1 ] && [ "$pane_state" -ne 2 ]; then
  : >"$supervisor_dir/definitive_gone"
  # gone+unknown is deliberately non-destructive; only known pane state can
  # authorize cleanup of this launch's retained session.
  [ "$pane_state" -ne 2 ] && launch_failed
  report_failure_evidence
  exit 4
fi
if [ "$state" -eq 0 ] && [ "$pane_state" -eq 0 ]; then launch_failed; fi
# Every remaining combination contains an unknown probe.  Never reset or kill
# a retained pane from an incomplete liveness picture.
report_failure_evidence
exit 4
}

set -m
supervisor_dir=$(mktemp -d "${TMPDIR:-/tmp}/rc-launch-supervisor.XXXXXX") || exit 4
supervisor_signal=
supervisor_cleanup() { rm -rf "$supervisor_dir"; }
group_alive() { kill -0 -- "-$poll_pgid" 2>/dev/null; }
supervisor_cancel() {
  if [ -n "${poll_pgid:-}" ]; then
    cancel_term_deadline=$((SECONDS + 3))
    kill -TERM -- "-$poll_pgid" 2>/dev/null || :
    while group_alive && [ "$SECONDS" -lt "$cancel_term_deadline" ]; do sleep 1; done
    group_alive && kill -KILL -- "-$poll_pgid" 2>/dev/null || :
    while group_alive; do sleep 1; done
    wait "$poll_pid" 2>/dev/null || :
  fi
  supervisor_cleanup
  [ "$supervisor_signal" = INT ] && exit 130
  exit 143
}
# PIN-5: the child blocks at this publication gate.  The parent records any
# signal, publishes its PID/PGID, then either kills/reaps it or releases it.
gate=$supervisor_dir/gate
mkfifo "$gate" || { supervisor_cleanup; exit 4; }
trap 'supervisor_signal=INT' INT
trap 'supervisor_signal=TERM' TERM
( IFS= read -r _ <"$gate"; launch_phase ) & poll_pid=$!
poll_pgid=$poll_pid
[ -z "$supervisor_signal" ] || supervisor_cancel
printf 'go\n' >"$gate"

term_sent=0
kill_sent=0
while group_alive; do
  [ -z "$supervisor_signal" ] || supervisor_cancel
  now=$SECONDS
  if [ "$now" -ge $((deadline + 3)) ] && [ "$term_sent" -eq 0 ]; then
    kill -TERM -- "-$poll_pgid" 2>/dev/null || :
    term_sent=1
  fi
  if [ "$now" -ge $((deadline + 5)) ] && [ "$kill_sent" -eq 0 ]; then
    kill -KILL -- "-$poll_pgid" 2>/dev/null || :
    kill_sent=1
    # Recheck immediately: an extra one-second supervisor sleep after KILL
    # would exceed the published timeout+6 bound on an unlucky tick.
    continue
  fi
  sleep 1
done
wait "$poll_pid"; poll_status=$?
if [ "$term_sent" -eq 1 ] || [ "$kill_sent" -eq 1 ]; then
  if [ -f "$supervisor_dir/url_printed" ]; then
    [ -f "$supervisor_dir/cleanup_done" ] || warn "could not confirm remain-on-exit cleanup for session $session"
    supervisor_cleanup
    exit 0
  fi
  if [ -f "$supervisor_dir/definitive_gone" ]; then supervisor_cleanup; exit 4; fi
  if [ -f "$supervisor_dir/last_alive" ]; then
    warn "tmux stopped responding before a Remote Control URL appeared; session $session was last confirmed running"
    supervisor_cleanup
    exit 3
  fi
  printf 'session %s ended before a Remote Control URL appeared:\nno pane output was captured\n' "$session" >&2
  supervisor_cleanup
  exit 4
fi
supervisor_cleanup
exit "$poll_status"
