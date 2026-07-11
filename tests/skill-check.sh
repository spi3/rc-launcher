#!/usr/bin/env bash
set -eu

root=$(cd -P -- "$(dirname -- "$0")/.." && pwd -P)
skill=$root/SKILL.md

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

[ "$(sed -n '1p' "$skill")" = '---' ] || fail 'first line must be ---'
[ "$(sed -n '2p' "$skill")" = 'name: rc-launcher' ] || fail 'name must be rc-launcher'
description=$(sed -n '3p' "$skill")
case "$description" in
  description:\ *) ;;
  *) fail 'description must be a single-line description field' ;;
esac
[ "$(sed -n '4p' "$skill")" = '---' ] || fail 'frontmatter must close on line 4'
[ -z "$(sed -n '5p' "$skill")" ] || fail 'blank line required after frontmatter'

body=$(sed -n '6,$p' "$skill")
for code in 0 2 3 4; do
  printf '%s\n' "$body" | grep -Eq "[Ee]xit code[^0-9]*$code([^0-9]|\\$)" || fail "body does not mention exit code $code"
done
printf '%s\n' "$body" | grep -Fq 'tmux ls' || fail 'body does not mention tmux ls'
printf '%s\n' "$body" | grep -Fq '<launcher-literal> <dir-literal> <name-literal>' || fail 'body does not render launch arguments as shell literals'
printf '%s\n' "$body" | grep -Fq 'original source as exactly one shell argument' || fail 'body does not require one name argument'
printf '%s\n' "$body" | grep -Fq 'export RC_LAUNCH_TMUX_SOCKET=<socket-literal>' || fail 'body does not export a shell-literal alternate socket'
printf '%s\n' "$body" | grep -Fq 'tmux -S <socket-literal>' || fail 'body does not document shell-literal alternate-socket tmux commands'
! printf '%s\n' "$body" | grep -Fq 'tmux_for_session' || fail 'body relays a non-persistent tmux helper'
for operation in \
  "tmux has-session -t '=rc-<name>'" \
  "tmux attach -t '=rc-<name>'" \
  "tmux kill-session -t '=rc-<name>'"; do
  printf '%s\n' "$body" | grep -Fq "$operation" || fail "body does not use an exact target for $operation"
done
for operation in \
  "tmux -S <socket-literal> has-session -t '=rc-<name>'" \
  "tmux -S <socket-literal> attach -t '=rc-<name>'" \
  "tmux -S <socket-literal> kill-session -t '=rc-<name>'"; do
  printf '%s\n' "$body" | grep -Fq "$operation" || fail "body does not use an exact alternate-socket target for $operation"
done
if ! awk '
  {
    line = $0
    while (match(line, /tmux( -S [^[:space:]]+)? (attach|has-session|kill-session)/)) {
      command = substr(line, RSTART)
      if (command !~ /^tmux( -S [^[:space:]]+)? (attach|has-session|kill-session) -t ('\''=rc-[^'\'']*'\''|<target-literal>)/) {
        print "unsafe tmux session command: " command > "/dev/stderr"
        unsafe = 1
      }
      line = substr(line, RSTART + RLENGTH)
    }
  }
  END { exit unsafe }
' "$skill"; then
  fail 'every documented tmux attach/has-session/kill command must use an exact =rc- target'
fi
printf '%s\n' "$body" | grep -Fq 'exits 130' || fail 'body does not mention cancellation exit 130'
printf '%s\n' "$body" | grep -Fq 'exits 143' || fail 'body does not mention cancellation exit 143'
printf '%s\n' "$body" | grep -Fq "tmux has-session -t '=rc-<name>'" || fail 'body does not probe the exact retained session'
printf '%s\n' "$body" | grep -Fqi 'Do not automatically relaunch' || fail 'body does not prohibit automatic relaunch after cancellation'
printf '%s\n' "$body" | grep -Fq 'basename of the physically resolved target directory' || fail 'body does not document the default name source'
printf '%s\n' "$body" | grep -Fq '(`/` uses `root`)' || fail 'body does not document the root name source'
printf '%s\n' "$body" | grep -Fq '[A-Za-z0-9_]' || fail 'body does not document preserved name characters'
printf '%s\n' "$body" | grep -Fq 'every leading `-` becomes `_`' || fail 'body does not document leading hyphen normalization'
printf '%s\n' "$body" | grep -Fq 'every other byte becomes `_`' || fail 'body does not document replacement normalization'
printf '%s\n' "$body" | grep -Fq 'Prefix that normalized value with `rc-`' || fail 'body does not document the session prefix'
printf '%s\n' "$body" | grep -Fqi 'bytewise under the C locale' || fail 'body does not document bytewise C-locale normalization'
printf '%s\n' "$body" | grep -Fq '`é` becomes `rc-__`' || fail 'body does not document non-ASCII name normalization'
printf '%s\n' "$body" | grep -Fq 'ASCII-safe explicit name' || fail 'body does not recommend an ASCII-safe explicit name'
printf '%s\n' "$body" | grep -Fq 'Never reproduce tmux commands embedded in launcher stderr' || fail 'body does not require exit-2 tmux-command rewriting'
printf '%s\n' "$body" | grep -Fq 'Render every' || fail 'body does not require shell-literal rendering'
printf '%s\n' "$body" | grep -Fq "replace each embedded \`'\` with \`'\"'\"'\`" || fail 'body does not document apostrophe-safe escaping'
printf '%s\n' "$body" | grep -Fq "'/tmp/o'\"'\"'connor.sock'" || fail 'body does not provide an apostrophe-safe socket example'
printf '%s\n' "$body" | grep -Fq 'interpolate a raw user-derived value into shell source' || fail 'body does not prohibit raw user-derived shell interpolation'
if ! awk '
  /^```sh/ { code = 1; next }
  code && /^```/ { code = 0; next }
  code && (/<dir>/ || /<socket>/ || (/<name>/ && !/rc-<name>/)) {
    print "unescaped user-derived shell placeholder: " $0 > "/dev/stderr"
    unsafe = 1
  }
  END { exit unsafe }
' "$skill"; then
  fail 'shell examples must use literal-rendered directory, name, and socket values'
fi
exit4=$(awk '/^\| Exit code 4 \|/ { print; exit }' "$skill")
[ -n "$exit4" ] || fail 'body does not contain an exit-4 action row'
printf '%s\n' "$exit4" | grep -Fqi 'tri-state recovery rule' || fail 'exit 4 does not use tri-state recovery'
printf '%s\n' "$exit4" | grep -Fqi 'uncertain retained state' || fail 'exit 4 does not report uncertain retained state'
printf '%s\n' "$exit4" | grep -Fqi 'no session was found' || fail 'exit 4 does not report an absent session'
! printf '%s\n' "$exit4" | grep -Fq 'tmux attach' || fail 'exit 4 must not provide attach guidance'
printf '%s\n' "$body" | grep -Fq 'Use this rule for both cancellation and exit 4' || fail 'tri-state recovery does not cover cancellation and exit 4'
printf '%s\n' "$body" | grep -Fq 'Only status 0 establishes that the session exists' || fail 'tri-state recovery does not require a successful exact probe'
printf '%s\n' "$body" | grep -Fq 'Only a successful listing with no line exactly equal to `rc-<name>` establishes' || fail 'tri-state recovery does not require a successful absent-session listing'
printf '%s\n' "$body" | grep -Fq 'unverifiable retained state' || fail 'tri-state recovery does not report unknown probe state'
printf '%s\n' "$body" | grep -Fq 'best-effort exact-target kill command' || fail 'tri-state recovery does not provide best-effort cleanup'
printf '%s\n' "$body" | grep -Fq 'prefer an exact full session name copied from' || fail 'management does not prefer a listed full session name'
printf '%s\n' "$body" | grep -Fq 'starts with `rc-` and contains no whitespace' || fail 'management does not validate full session names'
printf '%s\n' "$body" | grep -Fq 'render `=<full-session-name>` as one shell literal' || fail 'management does not render an exact full-session target'
printf '%s\n' "$body" | grep -Fq 'do not add another `rc-` prefix' || fail 'management does not prevent double prefixing'
printf '%s\n' "$body" | grep -Fq 'already-prefixed `rc-foo` stays `rc-foo`' || fail 'management does not cover already-prefixed names'
printf '%s\n' "$body" | grep -Fq '`rc-rc-foo`' || fail 'management does not reject double-prefixed names'
printf '%s\n' "$body" | grep -Fq 'friendly `demo name` becomes the full session name' || fail 'management does not cover friendly-name normalization'
printf '%s\n' "$body" | grep -Fq 'with `rc-` as the exact full name' || fail 'management does not resolve already-prefixed input exactly once'

printf '%s\n' 'skill contract check passed'
