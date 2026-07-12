#!/usr/bin/env bash
set -eu
unset RC_LAUNCH_TIMEOUT_SECS RC_LAUNCH_TMUX_SOCKET
unset STUB_CLAUDE_MODE STUB_CLAUDE_DELAY_SECS STUB_CLAUDE_URL STUB_CLAUDE_URL2 STUB_CLAUDE_RECORD_DIR STUB_CLAUDE_RACE_FILE

root=$(cd -P -- "$(dirname "$0")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/rc-launch-smoke.XXXXXX")
tmux_bin=$(command -v tmux)
bash_bin=$(command -v bash)
base_path=$PATH
mkdir -p "$tmp/bin" "$tmp/no-claude" "$tmp/no-tmux"
ln -s "$root/tests/fixtures/claude" "$tmp/bin/claude"
ln -s "$bash_bin" "$tmp/no-claude/bash"; ln -s "$tmux_bin" "$tmp/no-claude/tmux"
ln -s "$bash_bin" "$tmp/no-tmux/bash"
ln -s "$(command -v sleep)" "$tmp/no-tmux/sleep"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "expected [$2], got [$1]"; }
bytes_eq() { cmp -s "$1" "$2" || fail "files differ: $1 $2"; }
begin_case() {
  case_dir=$tmp/$1; socket=$case_dir/tmux.sock; target=$case_dir/target; record=$case_dir/record
  mkdir -p "$target" "$record"
  "$tmux_bin" -f /dev/null -S "$socket" new-session -d -s sentinel -c "$target" 'sleep 600'
  server_pid=$("$tmux_bin" -S "$socket" display-message -p -t sentinel '#{pid}')
  export RC_LAUNCH_TMUX_SOCKET=$socket
}
no_sessions() { ! "$tmux_bin" -S "$socket" list-sessions -F '#S' 2>/dev/null | grep -q '^rc-'; }
assert_server() { [ -n "${server_pid:-}" ] && kill -0 "$server_pid" 2>/dev/null && [ "$("$tmux_bin" -S "$socket" display-message -p -t sentinel '#{pid}' 2>/dev/null)" = "$server_pid" ] || fail "tmux server did not persist for $case_dir"; }
stop_server() { [ -n "${socket:-}" ] || return 0; "$tmux_bin" -S "$socket" kill-server 2>/dev/null || :; "$tmux_bin" -S "$socket" list-sessions >/dev/null 2>&1 && fail "tmux server survived cleanup for $case_dir" || :; }
end_case() { no_sessions || fail "leftover rc session in $case_dir"; stop_server; cd "$root"; rm -rf "$case_dir"; socket=; server_pid=; unset STUB_CLAUDE_MODE STUB_CLAUDE_DELAY_SECS STUB_CLAUDE_URL STUB_CLAUDE_URL2 STUB_CLAUDE_RACE_FILE; }
cleanup() { if [ -n "${launcher_pid:-}" ]; then kill "$launcher_pid" 2>/dev/null || :; wait "$launcher_pid" 2>/dev/null || :; fi; stop_server || :; cd "$root" 2>/dev/null || :; rm -rf "$tmp"; }
trap cleanup EXIT
set_tmux_environment() { if [ -n "$2" ]; then "$tmux_bin" -S "$socket" set-environment -g "$1" "$2"; else "$tmux_bin" -S "$socket" set-environment -gu "$1"; fi; }
set_stub_environment() {
  set_tmux_environment STUB_CLAUDE_RECORD_DIR "$record"
  set_tmux_environment STUB_CLAUDE_MODE "${STUB_CLAUDE_MODE:-}"
  set_tmux_environment STUB_CLAUDE_DELAY_SECS "${STUB_CLAUDE_DELAY_SECS:-}"
  set_tmux_environment STUB_CLAUDE_URL "${STUB_CLAUDE_URL:-}"
  set_tmux_environment STUB_CLAUDE_URL2 "${STUB_CLAUDE_URL2:-}"
  set_tmux_environment STUB_CLAUDE_RACE_FILE "${STUB_CLAUDE_RACE_FILE:-}"
}
run() {
  record=$case_dir/record-$1; shift; mkdir -p "$record"
  assert_server
  set_stub_environment
  set +e
  PATH="$tmp/bin:$base_path" STUB_CLAUDE_RECORD_DIR="$record" "$root/scripts/rc-launch.sh" "$@" >"$record/out" 2>"$record/err"
  status=$?
  set -e
  assert_server
}
kill_s() { "$tmux_bin" -S "$socket" kill-session -t "$1" 2>/dev/null || :; }
assert_exit_2() {
  assertion_path=$1; assertion_timeout=$2; shift 2; assert_server
  sessions_before=$("$tmux_bin" -S "$socket" list-sessions -F '#S' 2>/dev/null || :)
  set +e
  if [ -n "$assertion_timeout" ]; then PATH="$assertion_path" RC_LAUNCH_TIMEOUT_SECS="$assertion_timeout" "$root/scripts/rc-launch.sh" "$@" >"$case_dir/out" 2>"$case_dir/err"; else PATH="$assertion_path" "$root/scripts/rc-launch.sh" "$@" >"$case_dir/out" 2>"$case_dir/err"; fi
  s=$?; set -e
  eq "$s" 2; [ ! -s "$case_dir/out" ] || fail exit-2-stdout
  lines=$(wc -l < "$case_dir/err" | tr -d ' '); [ "$lines" = 1 ] || fail "expected one exit-2 error line, got $lines"
  sessions_after=$("$tmux_bin" -S "$socket" list-sessions -F '#S' 2>/dev/null || :)
  [ "$sessions_after" = "$sessions_before" ] || fail exit-2-session; assert_server
}

begin_case success
record=$case_dir/record-success; mkdir -p "$record"
assert_server
STUB_CLAUDE_DELAY_SECS=2
set_stub_environment
"$tmux_bin" -S "$socket" set-environment -g CLAUDECODE sentinel
"$tmux_bin" -S "$socket" set-environment -g CLAUDE_CODE_ENTRYPOINT sentinel
PATH="$tmp/bin:$base_path" CLAUDECODE=sentinel CLAUDE_CODE_ENTRYPOINT=sentinel STUB_CLAUDE_RECORD_DIR="$record" STUB_CLAUDE_DELAY_SECS=2 RC_LAUNCH_TIMEOUT_SECS=5 "$root/scripts/rc-launch.sh" "$target" 'demo name' >"$record/out" 2>"$record/err" & launcher_pid=$!; p=$launcher_pid
sleep 1
eq "$("$tmux_bin" -S "$socket" show-options -w -t rc-demo_name remain-on-exit)" 'remain-on-exit on'
wait "$p"; launcher_pid=; eq "$?" 0; assert_server
printf '%s\n' 'https://claude.ai/remote/stub0123456789abcdef' >"$case_dir/expected"; bytes_eq "$record/out" "$case_dir/expected"
eq "$(cat "$record/cwd")" "$target"; eq "$(wc -l < "$record/argv" | tr -d ' ')" 2
grep -q '^STUB_CLAUDE_DELAY_SECS=2$' "$record/env" || fail delay-not-propagated
printf '%s\n%s\n' --remote-control demo_name >"$case_dir/expected-argv"; bytes_eq "$record/argv" "$case_dir/expected-argv"
! grep -Eq '^(CLAUDECODE|CLAUDE_CODE_ENTRYPOINT)=' "$record/env" || fail guards
eq "$("$tmux_bin" -S "$socket" show-options -w -t rc-demo_name remain-on-exit)" 'remain-on-exit off'; kill_s rc-demo_name; end_case

begin_case delayed
RC_LAUNCH_TIMEOUT_SECS='' run emptytimeout "$target" emptytimeout; eq "$status" 0; kill_s rc-emptytimeout
STUB_CLAUDE_DELAY_SECS=1 RC_LAUNCH_TIMEOUT_SECS=3 run delayed "$target" delayed; eq "$status" 0; kill_s rc-delayed; end_case

begin_case never
STUB_CLAUDE_MODE=never RC_LAUNCH_TIMEOUT_SECS=1 run never "$target" never; eq "$status" 3; [ ! -s "$record/out" ] || fail stdout
grep -q 'session rc-never' "$record/err"; grep -q 'tmux attach -t rc-never' "$record/err"; grep -q 'tmux kill-session -t rc-never' "$record/err"
eq "$("$tmux_bin" -S "$socket" show-options -w -t rc-never remain-on-exit)" 'remain-on-exit off'; kill_s rc-never; end_case

begin_case trust
STUB_CLAUDE_MODE=trust RC_LAUNCH_TIMEOUT_SECS=3 run trust "$target" trust; eq "$status" 5; [ ! -s "$record/out" ] || fail trust-stdout
grep -q 'session rc-trust is blocked on Claude Code' "$record/err" || fail trust-message
grep -q 'tmux attach -t =rc-trust' "$record/err" || fail trust-attach
grep -q 'tmux kill-session -t =rc-trust' "$record/err" || fail trust-kill
"$tmux_bin" -S "$socket" has-session -t '=rc-trust' || fail trust-session
eq "$("$tmux_bin" -S "$socket" show-options -w -t rc-trust remain-on-exit)" 'remain-on-exit on'; kill_s rc-trust; end_case

begin_case trust-continue
"$tmux_bin" -S "$socket" set-option -g default-size 80x80
STUB_CLAUDE_MODE=trust-continue RC_LAUNCH_TIMEOUT_SECS=2 run trust-continue "$target" trust-continue; eq "$status" 3; [ ! -s "$record/out" ] || fail trust-continue-stdout
! grep -q 'blocked on Claude Code' "$record/err" || fail trust-continue-stale-prompt; kill_s rc-trust-continue; end_case

begin_case trust-permissions
STUB_CLAUDE_MODE=trust-permissions RC_LAUNCH_TIMEOUT_SECS=3 run trust-permissions "$target" trust-permissions; eq "$status" 5; [ ! -s "$record/out" ] || fail trust-permissions-stdout
grep -q 'session rc-trust-permissions is blocked on Claude Code' "$record/err" || fail trust-permissions-message
"$tmux_bin" -S "$socket" has-session -t '=rc-trust-permissions' || fail trust-permissions-session
eq "$("$tmux_bin" -S "$socket" show-options -w -t rc-trust-permissions remain-on-exit)" 'remain-on-exit on'; kill_s rc-trust-permissions; end_case

begin_case trust-permissions-continue
"$tmux_bin" -S "$socket" set-option -g default-size 80x80
STUB_CLAUDE_MODE=trust-permissions-continue RC_LAUNCH_TIMEOUT_SECS=2 run trust-permissions-continue "$target" trust-permissions-continue; eq "$status" 3; [ ! -s "$record/out" ] || fail trust-permissions-continue-stdout
! grep -q 'blocked on Claude Code' "$record/err" || fail trust-permissions-continue-stale-prompt; kill_s rc-trust-permissions-continue; end_case

begin_case trust-race
mkdir "$case_dir/bin"; race_release=$case_dir/release
printf '%s\n' '#!/usr/bin/env bash' \
  'scrollback=0; previous=; command_name=' \
  'for arg in "$@"; do [ "$previous" = -S ] && [ "$arg" = - ] && scrollback=1; [ "$arg" = capture-pane ] && command_name=capture-pane; previous=$arg; done' \
  'if [ "$command_name" = capture-pane ] && [ "$scrollback" -eq 0 ]; then touch "$STUB_CLAUDE_RACE_FILE"; sleep 1; fi' \
  'exec "$TMUX_REAL" "$@"' >"$case_dir/bin/tmux"
chmod 755 "$case_dir/bin/tmux"
STUB_CLAUDE_MODE=trust-race STUB_CLAUDE_RACE_FILE=$race_release; set_stub_environment
set +e
PATH="$case_dir/bin:$tmp/bin:$base_path" TMUX_REAL="$tmux_bin" STUB_CLAUDE_RECORD_DIR="$record" STUB_CLAUDE_MODE=trust-race STUB_CLAUDE_RACE_FILE="$race_release" RC_LAUNCH_TIMEOUT_SECS=3 "$root/scripts/rc-launch.sh" "$target" trust-race >"$case_dir/out" 2>"$case_dir/err"
status=$?
set -e
eq "$status" 4; [ ! -s "$case_dir/out" ] || fail trust-race-stdout
"$tmux_bin" -S "$socket" has-session -t '=rc-trust-race' || fail trust-race-session
eq "$("$tmux_bin" -S "$socket" show-options -w -t rc-trust-race remain-on-exit)" 'remain-on-exit on'; kill_s rc-trust-race; end_case

begin_case exiting
STUB_CLAUDE_MODE=exit run exiting "$target" exiting; eq "$status" 4; [ ! -s "$record/out" ] || fail stdout
grep -Eq 'RC_STUB_FATAL|^no pane output was captured$' "$record/err"; ! grep -q 'attach -t' "$record/err" || fail attach; end_case

begin_case bare-url
STUB_CLAUDE_URL='https://claude.ai/' STUB_CLAUDE_MODE=url RC_LAUNCH_TIMEOUT_SECS=1 run bare "$target" bare; eq "$status" 3; [ ! -s "$record/out" ] || fail bare-url; kill_s rc-bare; end_case

begin_case paths
space="$case_dir/a space"; mkdir "$space"; run spaces "$space"; eq "$status" 0; eq "$(cat "$record/cwd")" "$space"; kill_s rc-a_space
cd "$case_dir"; run relative target; eq "$status" 0; eq "$(cat "$record/cwd")" "$target"; kill_s rc-target
ln -s "$target" "$case_dir/link"; run symlink "$case_dir/link"; eq "$status" 0; eq "$(cat "$record/cwd")" "$target"; kill_s rc-target
run root /; eq "$status" 0; eq "$(sed -n '2p' "$record/argv")" root; kill_s rc-root
run names "$target" 'a b!!c'; eq "$status" 0; eq "$(sed -n '2p' "$record/argv")" a_b__c; kill_s rc-a_b__c
run dash "$target" --x; eq "$status" 0; eq "$(sed -n '2p' "$record/argv")" __x; kill_s rc-__x; end_case

begin_case urls
STUB_CLAUDE_URL="https://claude.ai/remote/strip')].," run strip "$target" strip; eq "$status" 0; printf '%s\n' 'https://claude.ai/remote/strip' >"$case_dir/expected"; bytes_eq "$record/out" "$case_dir/expected"; kill_s rc-strip
STUB_CLAUDE_URL2='https://claude.ai/remote/second' run multi "$target" multi; eq "$status" 0; printf '%s\n' 'https://claude.ai/remote/stub0123456789abcdef' >"$case_dir/expected"; bytes_eq "$record/out" "$case_dir/expected"; kill_s rc-multi; end_case

begin_case glob-url
STUB_CLAUDE_URL='https://claude.ai/remote/*)' run glob "$target" glob; eq "$status" 0; printf '%s\n' 'https://claude.ai/remote/*' >"$case_dir/expected"; bytes_eq "$record/out" "$case_dir/expected"; kill_s rc-glob; end_case

begin_case base-index
"$tmux_bin" -S "$socket" set-option -g base-index 1
run indexed "$target" indexed; eq "$status" 0; kill_s rc-indexed; end_case

begin_case collision
"$tmux_bin" -S "$socket" new-session -d -s rc-collision -c "$target" 'sleep 60'; "$tmux_bin" -S "$socket" set-option -w -t rc-collision remain-on-exit on
oldpid=$("$tmux_bin" -S "$socket" list-panes -t rc-collision -F '#{pane_pid}')
assert_exit_2 "$tmp/bin:$base_path" '' "$target" collision
grep -q 'session rc-collision' "$case_dir/err"; grep -q 'tmux attach -t rc-collision' "$case_dir/err"; grep -q 'tmux kill-session -t rc-collision' "$case_dir/err"
eq "$("$tmux_bin" -S "$socket" list-panes -t rc-collision -F '#{pane_pid}')" "$oldpid"; eq "$("$tmux_bin" -S "$socket" show-options -w -t rc-collision remain-on-exit)" 'remain-on-exit on'; kill_s rc-collision; end_case

begin_case prefix
"$tmux_bin" -S "$socket" new-session -d -s rc-foobar -c "$target" 'sleep 60'; "$tmux_bin" -S "$socket" set-option -w -t '=rc-foobar:0' remain-on-exit on
oldpid=$("$tmux_bin" -S "$socket" list-panes -t '=rc-foobar:0' -F '#{pane_pid}')
run foo "$target" foo; eq "$status" 0; kill_s rc-foo
eq "$("$tmux_bin" -S "$socket" list-panes -t '=rc-foobar:0' -F '#{pane_pid}')" "$oldpid"; eq "$("$tmux_bin" -S "$socket" show-options -w -t '=rc-foobar:0' remain-on-exit)" 'remain-on-exit on'; kill_s rc-foobar; end_case

for sig in TERM INT; do
  begin_case signal-$sig
  record=$case_dir/record; STUB_CLAUDE_MODE=never; assert_server; set_stub_environment; started=$(date +%s)
  pidfile=$case_dir/launcher.pid
  # A non-interactive shell gives ordinary asynchronous children SIGINT=ignore.
  # Start the launcher from a job-control subshell so its own child receives
  # the default disposition and can exercise the launcher's INT trap.
  (
    set -m
    PATH="$tmp/bin:$base_path" STUB_CLAUDE_RECORD_DIR="$record" STUB_CLAUDE_MODE=never RC_LAUNCH_TIMEOUT_SECS=5 "$root/scripts/rc-launch.sh" "$target" "sig$sig" >"$record/out" 2>"$record/err" &
    echo "$!" >"$pidfile"
    set +e
    wait "$!"
    exit "$?"
  ) & signal_runner_pid=$!
  while [ ! -s "$pidfile" ]; do sleep 1; done
  launcher_pid=$(cat "$pidfile"); p=$launcher_pid
  sleep 1; kill -"$sig" "$p"
  set +e; wait "$signal_runner_pid"; signal_status=$?; set -e
  launcher_pid=; signal_runner_pid=; [ "$signal_status" -ne 0 ] || fail "$sig did not interrupt launcher"; [ $(( $(date +%s) - started )) -lt 5 ] || fail "$sig reached timeout"; assert_server; "$tmux_bin" -S "$socket" has-session -t "=rc-sig$sig" || fail signal; kill_s "rc-sig$sig"; end_case
done

begin_case lost-server
record=$case_dir/record; STUB_CLAUDE_MODE=never; set_stub_environment
PATH="$tmp/bin:$base_path" STUB_CLAUDE_RECORD_DIR="$record" STUB_CLAUDE_MODE=never RC_LAUNCH_TIMEOUT_SECS=10 "$root/scripts/rc-launch.sh" "$target" lost >"$record/out" 2>"$record/err" & launcher_pid=$!; p=$launcher_pid; lost_started=$(date +%s)
sleep 1; "$tmux_bin" -S "$socket" kill-session -t '=rc-lost'; set +e; wait "$p"; lost_status=$?; set -e; launcher_pid=
eq "$lost_status" 4; [ ! -s "$record/out" ] || fail lost-server-stdout; [ $(( $(date +%s) - lost_started )) -lt 5 ] || fail lost-server-not-prompt; grep -Eq 'RC stub starting|no pane output was captured' "$record/err"; assert_server; unset STUB_CLAUDE_MODE; end_case

# Make the final pane_dead RPC fail.  Unknown liveness must leave retained
# evidence and remain-on-exit untouched; the production final probe uses the
# same path after a dead retained pane.
begin_case final-pane-unknown
mkdir "$case_dir/bin"
printf '%s\n' '#!/usr/bin/env bash' \
  'for arg in "$@"; do' \
  '  if [ "$arg" = display-message ]; then' \
  '    n=0; [ -f "$TMUX_FAIL_COUNTER" ] && n=$(cat "$TMUX_FAIL_COUNTER")' \
  '    n=$((n + 1)); printf "%s\\n" "$n" >"$TMUX_FAIL_COUNTER"' \
  '    [ "$n" -ge 2 ] && exit 1' \
  '  fi' \
  'done' \
  'exec "$TMUX_REAL" "$@"' >"$case_dir/bin/tmux"
chmod 755 "$case_dir/bin/tmux"
record=$case_dir/record; STUB_CLAUDE_MODE=never; set_stub_environment
set +e
PATH="$case_dir/bin:$tmp/bin:$base_path" TMUX_REAL="$tmux_bin" TMUX_FAIL_COUNTER="$case_dir/count" STUB_CLAUDE_RECORD_DIR="$record" STUB_CLAUDE_MODE=never RC_LAUNCH_TIMEOUT_SECS=2 "$root/scripts/rc-launch.sh" "$target" finalunknown >"$record/out" 2>"$record/err"
status=$?
set -e
assert_server
eq "$status" 4; [ ! -s "$record/out" ] || fail final-pane-unknown-stdout
grep -Eq 'RC stub starting|no pane output was captured' "$record/err" || fail final-pane-unknown-evidence
"$tmux_bin" -S "$socket" has-session -t '=rc-finalunknown' || fail final-pane-unknown-session
unknown_window=$("$tmux_bin" -S "$socket" list-windows -t '=rc-finalunknown' -F '#{window_id}')
eq "$("$tmux_bin" -S "$socket" show-options -w -t "$unknown_window" remain-on-exit)" 'remain-on-exit on'
kill_s rc-finalunknown; unset STUB_CLAUDE_MODE; end_case

# A tmux client that wedges after session creation must be killed as part of
# the polling group.  The server (and therefore the launched session) is not
# in that group and remains usable.
begin_case wedged-client
mkdir "$case_dir/bin"
printf '%s\n' '#!/usr/bin/env bash' \
  'for arg in "$@"; do [ "$arg" = capture-pane ] && { touch "$TMUX_WEDGE_STARTED"; sleep 30 & wedge_pid=$!; printf "%s\\n" "$wedge_pid" >"$TMUX_WEDGE_PID"; wait "$wedge_pid"; }; done' \
  'exec "$TMUX_REAL" "$@"' >"$case_dir/bin/tmux"
chmod 755 "$case_dir/bin/tmux"
record=$case_dir/record; STUB_CLAUDE_MODE=never; set_stub_environment; started=$(date +%s)
set +e
PATH="$case_dir/bin:$tmp/bin:$base_path" TMUX_REAL="$tmux_bin" TMUX_WEDGE_STARTED="$case_dir/wedged" TMUX_WEDGE_PID="$case_dir/wedged.pid" STUB_CLAUDE_RECORD_DIR="$record" STUB_CLAUDE_MODE=never RC_LAUNCH_TIMEOUT_SECS=1 "$root/scripts/rc-launch.sh" "$target" wedged >"$case_dir/out" 2>"$case_dir/err"
status=$?
set -e
eq "$status" 4; [ ! -s "$case_dir/out" ] || fail wedged-client-stdout
[ $(( $(date +%s) - started )) -le 6 ] || fail wedged-client-budget
[ -f "$case_dir/wedged" ] || fail wedged-client-not-reached
[ -s "$case_dir/wedged.pid" ] || fail wedged-client-no-child
! kill -0 "$(cat "$case_dir/wedged.pid")" 2>/dev/null || fail wedged-client-child-survived
assert_server; "$tmux_bin" -S "$socket" has-session -t '=rc-wedged' || fail wedged-client-session
kill_s rc-wedged; unset STUB_CLAUDE_MODE; end_case

# Once stdout contains a URL, a stuck remain-on-exit reset is housekeeping:
# the URL remains the only stdout line and the supervisor reports success.
begin_case url-before-wedge
mkdir "$case_dir/bin"
printf '%s\n' '#!/usr/bin/env bash' \
  'previous=; for arg in "$@"; do [ "$previous" = remain-on-exit ] && [ "$arg" = off ] && { touch "$TMUX_WEDGE_STARTED"; sleep 30 & wedge_pid=$!; printf "%s\\n" "$wedge_pid" >"$TMUX_WEDGE_PID"; wait "$wedge_pid"; }; previous=$arg; done' \
  'exec "$TMUX_REAL" "$@"' >"$case_dir/bin/tmux"
chmod 755 "$case_dir/bin/tmux"
record=$case_dir/record; set_stub_environment; started=$(date +%s)
set +e
PATH="$case_dir/bin:$tmp/bin:$base_path" TMUX_REAL="$tmux_bin" TMUX_WEDGE_STARTED="$case_dir/wedged" TMUX_WEDGE_PID="$case_dir/wedged.pid" STUB_CLAUDE_RECORD_DIR="$record" RC_LAUNCH_TIMEOUT_SECS=1 "$root/scripts/rc-launch.sh" "$target" url-wedge >"$case_dir/out" 2>"$case_dir/err"
status=$?
set -e
eq "$status" 0; printf '%s\n' 'https://claude.ai/remote/stub0123456789abcdef' >"$case_dir/expected"; bytes_eq "$case_dir/out" "$case_dir/expected"
[ $(( $(date +%s) - started )) -le 6 ] || fail url-before-wedge-budget
[ -f "$case_dir/wedged" ] || fail url-before-wedge-not-reached
[ -s "$case_dir/wedged.pid" ] || fail url-before-wedge-no-child
! kill -0 "$(cat "$case_dir/wedged.pid")" 2>/dev/null || fail url-before-wedge-child-survived
assert_server; kill_s rc-url-wedge; end_case

# A pre-existing server with stale PATH must still launch the validated stub PATH.
case_dir=$tmp/stale-path; socket=$case_dir/tmux.sock; target=$case_dir/target; record=$case_dir/record; mkdir -p "$target" "$record"
env PATH="$tmp/no-tmux" "$tmux_bin" -f /dev/null -S "$socket" new-session -d -s sentinel -c "$target" 'sleep 600'
server_pid=$("$tmux_bin" -S "$socket" display-message -p -t sentinel '#{pid}'); export RC_LAUNCH_TMUX_SOCKET=$socket; assert_server
run stale "$target" stale; eq "$status" 0; kill_s rc-stale; end_case

# Preflight cases use a fresh config-free server too.
begin_case preflight
good_path="$tmp/bin:$base_path"
assert_exit_2 "$good_path" ''
assert_exit_2 "$good_path" '' a b c
assert_exit_2 "$good_path" '' ''
assert_exit_2 "$good_path" '' "$case_dir/missing"
touch "$case_dir/file"; assert_exit_2 "$good_path" '' "$case_dir/file"
assert_exit_2 "$good_path" '' "$target" ''
assert_exit_2 "$good_path" 0 "$target"
assert_exit_2 "$good_path" abc "$target"
assert_exit_2 "$tmp/no-claude" '' "$target"
assert_exit_2 "$tmp/bin:$tmp/no-tmux" '' "$target"
# A shell function is not executable by env in the tmux command.
claude() { :; }
export -f claude
assert_exit_2 "$good_path" '' "$target"
unset -f claude
# run_tmux deliberately bypasses functions, so preflight must reject one too.
tmux() { :; }
export -f tmux
assert_exit_2 "$tmp/no-tmux" '' "$target"
unset -f tmux
end_case

# Resolve a relative PATH entry while still in the caller directory.  The
# target supplies different executables at the same relative paths; success
# proves both the validated caller executable and env were invoked by absolute
# path after tmux changes into the target directory.
begin_case relative-path-executable
caller=$case_dir/caller; mkdir -p "$caller/bin" "$target/bin"
ln -s "$root/tests/fixtures/claude" "$caller/bin/claude"
ln -s /bin/false "$target/bin/claude"
ln -s /bin/false "$target/bin/env"
record=$case_dir/record-relative; mkdir -p "$record"
set_stub_environment
assert_server
cd "$caller"
set +e
PATH="bin:$base_path" STUB_CLAUDE_RECORD_DIR="$record" RC_LAUNCH_TIMEOUT_SECS=3 "$root/scripts/rc-launch.sh" "$target" relative-exec >"$record/out" 2>"$record/err"
status=$?
set -e
cd "$root"
eq "$status" 0; [ -f "$record/argv" ] || fail relative-path-executable
kill_s rc-relative-exec; assert_server; end_case

# Simultaneous launchers for one name must leave one winning session and make
# the loser use the ordinary one-line collision exit instead of exit 4.
begin_case concurrent-collision
record=$case_dir/record; STUB_CLAUDE_MODE=never; set_stub_environment
mkdir "$case_dir/bin"
printf '%s\n' '#!/usr/bin/env bash' \
  'for arg in "$@"; do [ "$arg" = has-session ] && command_name=has-session; done' \
  'if [ "${command_name:-}" = has-session ] && [ ! -f "$TMUX_BARRIER_RELEASE" ]; then' \
  '  while ! mkdir "$TMUX_BARRIER_LOCK" 2>/dev/null; do sleep 0.05; done' \
  '  n=0; [ -f "$TMUX_BARRIER_COUNT" ] && n=$(cat "$TMUX_BARRIER_COUNT"); n=$((n + 1)); printf "%s\\n" "$n" >"$TMUX_BARRIER_COUNT"; rmdir "$TMUX_BARRIER_LOCK"' \
  '  while [ "$(cat "$TMUX_BARRIER_COUNT")" -lt 2 ]; do sleep 0.05; done; : >"$TMUX_BARRIER_RELEASE"' \
  'fi' \
  'exec "$TMUX_REAL" "$@"' >"$case_dir/bin/tmux"
chmod 755 "$case_dir/bin/tmux"
set +e
PATH="$case_dir/bin:$tmp/bin:$base_path" TMUX_REAL="$tmux_bin" TMUX_BARRIER_LOCK="$case_dir/lock" TMUX_BARRIER_COUNT="$case_dir/count" TMUX_BARRIER_RELEASE="$case_dir/release" STUB_CLAUDE_RECORD_DIR="$record" STUB_CLAUDE_MODE=never RC_LAUNCH_TIMEOUT_SECS=2 "$root/scripts/rc-launch.sh" "$target" concurrent >"$case_dir/one.out" 2>"$case_dir/one.err" & one_pid=$!
PATH="$case_dir/bin:$tmp/bin:$base_path" TMUX_REAL="$tmux_bin" TMUX_BARRIER_LOCK="$case_dir/lock" TMUX_BARRIER_COUNT="$case_dir/count" TMUX_BARRIER_RELEASE="$case_dir/release" STUB_CLAUDE_RECORD_DIR="$record" STUB_CLAUDE_MODE=never RC_LAUNCH_TIMEOUT_SECS=2 "$root/scripts/rc-launch.sh" "$target" concurrent >"$case_dir/two.out" 2>"$case_dir/two.err" & two_pid=$!
wait "$one_pid"; one_status=$?
wait "$two_pid"; two_status=$?
set -e
assert_server
if [ "$one_status" = 2 ]; then collision_out=$case_dir/one.out; collision_err=$case_dir/one.err; winner_status=$two_status; else collision_out=$case_dir/two.out; collision_err=$case_dir/two.err; winner_status=$one_status; fi
eq "$winner_status" 3; [ ! -s "$collision_out" ] || fail concurrent-collision-stdout
eq "$(wc -l < "$collision_err" | tr -d ' ')" 1
grep -q 'session rc-concurrent already exists' "$collision_err" || fail concurrent-collision-message
[ -f "$case_dir/release" ] || fail concurrent-collision-barrier
"$tmux_bin" -S "$socket" has-session -t '=rc-concurrent' || fail concurrent-collision-session
kill_s rc-concurrent; unset STUB_CLAUDE_MODE; end_case

# The absolute budget starts before preflight.  Wedge the first has-session
# client and a TERM-resistant descendant; neither may outlive deadline+grace.
begin_case preflight-wedged-has-session
mkdir "$case_dir/bin"
printf '%s\n' '#!/usr/bin/env bash' \
  'for arg in "$@"; do [ "$arg" = has-session ] && { trap "" TERM; sleep 30 & child=$!; trap "" TERM; printf "%s\\n" "$child" >"$TMUX_WEDGE_PID"; wait "$child"; }; done' \
  'exec "$TMUX_REAL" "$@"' >"$case_dir/bin/tmux"
chmod 755 "$case_dir/bin/tmux"
started=$(date +%s)
set +e
PATH="$case_dir/bin:$tmp/bin:$base_path" TMUX_REAL="$tmux_bin" TMUX_WEDGE_PID="$case_dir/wedged.pid" STUB_CLAUDE_RECORD_DIR="$record" RC_LAUNCH_TIMEOUT_SECS=1 "$root/scripts/rc-launch.sh" "$target" preflight-wedge >"$case_dir/out" 2>"$case_dir/err"
status=$?
set -e
eq "$status" 4; [ $(( $(date +%s) - started )) -le 7 ] || fail preflight-wedge-budget
[ -s "$case_dir/wedged.pid" ] || fail preflight-wedge-no-child
! kill -0 "$(cat "$case_dir/wedged.pid")" 2>/dev/null || fail preflight-wedge-child-survived
assert_server; no_sessions || fail preflight-wedge-session; end_case

# /proc is not a socket-creation location, regardless of caller privileges.
bad=/proc/rc-launcher-smoke/tmux.sock
mkdir -p "$tmp/failure-record"
set +e; PATH="$tmp/bin:$base_path" STUB_CLAUDE_RECORD_DIR="$tmp/failure-record" RC_LAUNCH_TMUX_SOCKET="$bad" "$root/scripts/rc-launch.sh" "$tmp" failed >"$tmp/fail-out" 2>"$tmp/fail-err"; s=$?; set -e
eq "$s" 4; [ ! -s "$tmp/fail-out" ] || fail new-session-stdout; grep -F "$bad" "$tmp/fail-err" >/dev/null || fail new-session-tmux-stderr; [ ! -S "$bad" ] || fail new-session-socket

grep -q 'capture-pane -p -S - -J' "$root/scripts/rc-launch.sh" || fail capture
[ "$(grep -c 'command tmux' "$root/scripts/rc-launch.sh")" -eq 1 ] || fail tmux-wrapper
! grep -Eq 'set -x|mapfile|declare -A|\$\{[^}]*,,|(^|[[:space:]])(timeout|realpath)([[:space:]]|$)' "$root/scripts/rc-launch.sh" || fail static
printf '%s\n' 'smoke tests passed'
