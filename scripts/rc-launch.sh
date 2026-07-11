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
if run_tmux has-session -t "$session_target" 2>/dev/null; then usage_error "session $session already exists; use tmux attach -t $session or tmux kill-session -t $session"; fi
SECONDS=0
launch_seconds=0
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
# An interrupted launcher deliberately leaves its detached session alone.
trap 'exit 130' INT
trap 'exit 143' TERM
last_capture=; deadline_url=; deadline=$timeout; next_tick=0; setup_failed=0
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
  now=$((SECONDS - launch_seconds))
  [ "$now" -ge "$deadline" ] && break
  if [ "$now" -lt "$next_tick" ]; then sleep $((next_tick - now)); continue; fi
  next_tick=$((now + 1))
  if capture=$(run_tmux capture-pane -p -S - -J -t "$pane_id" 2>/dev/null); then
    last_capture=$capture; url=$(extract_url "$capture")
    if [ -n "$url" ]; then
      if [ $((SECONDS - launch_seconds)) -lt "$deadline" ]; then printf '%s\n' "$url"; reset_remain_on_exit; exit 0; fi
      deadline_url=$url
    fi
  fi
  [ "$SECONDS" -ge "$deadline" ] && break
  session_state; state=$?
  [ "$SECONDS" -ge "$deadline" ] && break
  pane_dead; pane_state=$?
  [ "$SECONDS" -ge "$deadline" ] && break
  if [ "$state" -eq 1 ] || [ "$pane_state" -eq 0 ]; then launch_failed; fi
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
session_state || :
pane_dead final; pane_state=$?
# Only a current live-pane result authorizes remain-on-exit reset.  A URL
# still wins, but unknown/dead paths intentionally leave retained evidence.
if [ -n "$final_url" ] || [ -n "$deadline_url" ]; then
  if [ -n "$final_url" ]; then printf '%s\n' "$final_url"; else printf '%s\n' "$deadline_url"; fi
  [ "$pane_state" -eq 1 ] && reset_remain_on_exit
  exit 0
fi
if [ "$pane_state" -eq 1 ]; then
  reset_remain_on_exit
  printf 'session %s is still running without a Remote Control URL; use tmux attach -t %s or tmux kill-session -t %s\n' "$session" "$session" "$session" >&2
  exit 3
fi
if [ "$pane_state" -eq 0 ]; then launch_failed; fi
# A failed final pane probe is unknown regardless of session_state; never
# reset or kill a retained pane based on stale liveness.
report_failure_evidence
exit 4
