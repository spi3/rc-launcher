#!/usr/bin/env bash

set -eu

SOURCE=${BASH_SOURCE[0]}
TEST_DIR=$(cd -P "$(dirname "$SOURCE")" && pwd)
REPO_ROOT=$(cd -P "$TEST_DIR/.." && pwd)
INSTALLER=$REPO_ROOT/install.sh
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/rc-launcher-install.XXXXXX")

cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT HUP INT TERM

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

expect_success() {
  if ! "$@"; then
    fail "expected success: $*"
  fi
}

expect_failure() {
  if "$@"; then
    fail "expected failure: $*"
  fi
}

new_home() {
  HOME_DIR=$TMP_ROOT/$1
  mkdir -p "$HOME_DIR/outside"
  DESTINATION=$HOME_DIR/.claude/skills/rc-launcher
}

run_from_outside() {
  OUTSIDE=$HOME_DIR/outside
  mkdir -p "$OUTSIDE"
  (cd "$OUTSIDE" && HOME="$HOME_DIR" "$INSTALLER")
}

run_via_checkout_link() {
  OUTSIDE=$HOME_DIR/outside-link
  CHECKOUT_LINK=$HOME_DIR/source-checkout-link
  mkdir -p "$OUTSIDE"
  ln -s "$REPO_ROOT" "$CHECKOUT_LINK"
  (cd "$OUTSIDE" && HOME="$HOME_DIR" "$CHECKOUT_LINK/install.sh")
}

snapshot_fixture() {
  SNAPSHOT=$1
  (
    cd "$HOME_DIR"
    find . ! -name .snapshot-before ! -name .snapshot-after -print | LC_ALL=C sort | while IFS= read -r PATHNAME; do
      if [ -L "$PATHNAME" ]; then
        printf 'link %s %s\n' "$PATHNAME" "$(readlink "$PATHNAME")"
      elif [ -f "$PATHNAME" ]; then
        printf 'file %s ' "$PATHNAME"
        od -An -tx1 "$PATHNAME" | tr -d ' \n'
        printf '\n'
      elif [ -d "$PATHNAME" ]; then
        printf 'directory %s\n' "$PATHNAME"
      else
        printf 'other %s\n' "$PATHNAME"
      fi
    done
  ) >"$SNAPSHOT"
}

assert_refused_unchanged() {
  snapshot_fixture "$HOME_DIR/.snapshot-before"
  if OUTPUT=$(run_from_outside 2>&1); then
    fail 'expected installer refusal'
  fi
  snapshot_fixture "$HOME_DIR/.snapshot-after"
  cmp "$HOME_DIR/.snapshot-before" "$HOME_DIR/.snapshot-after" || fail 'refused fixture changed'
}

assert_points_to_repo() {
  [ -L "$DESTINATION" ] || fail "destination is not a symlink: $DESTINATION"
  ACTUAL=$(cd -P "$DESTINATION" && pwd)
  [ "$ACTUAL" = "$REPO_ROOT" ] || fail "destination points to $ACTUAL, expected $REPO_ROOT"
}

new_home absent
OUTPUT=$(run_from_outside)
assert_points_to_repo
printf '%s\n' "$OUTPUT" | grep -q 'Installed rc-launcher at' || fail 'missing install message'
printf '%s\n' "$OUTPUT" | grep -q 'git pull' || fail 'missing git pull message'

new_home correct-link
mkdir -p "$(dirname "$DESTINATION")"
ln -s "$REPO_ROOT" "$DESTINATION"
BEFORE_LINK=$(readlink "$DESTINATION")
OUTPUT=$(run_from_outside)
[ "$(readlink "$DESTINATION")" = "$BEFORE_LINK" ] || fail 'correct symlink changed'
printf '%s\n' "$OUTPUT" | grep -q 'already installed' || fail 'missing already installed message'

new_home dangling-link
mkdir -p "$(dirname "$DESTINATION")"
ln -s "$HOME_DIR/missing-target" "$DESTINATION"
BEFORE_LINK=$(readlink "$DESTINATION")
assert_refused_unchanged
[ "$(readlink "$DESTINATION")" = "$BEFORE_LINK" ] || fail 'broken symlink changed'
printf '%s\n' "$OUTPUT" | grep -Fq "rm '$DESTINATION'" || fail 'missing broken-link remediation'
printf '%s\n' "$OUTPUT" | grep -q 'rerun install.sh' || fail 'missing rerun instruction'

new_home multi-hop-dangling-link
mkdir -p "$(dirname "$DESTINATION")"
ln -s "$HOME_DIR/intermediate-link" "$DESTINATION"
ln -s "$HOME_DIR/missing-terminal" "$HOME_DIR/intermediate-link"
BEFORE_LINK=$(readlink "$DESTINATION")
assert_refused_unchanged
[ "$(readlink "$DESTINATION")" = "$BEFORE_LINK" ] || fail 'multi-hop broken symlink changed'
printf '%s\n' "$OUTPUT" | grep -Fq "rm '$DESTINATION'" || fail 'missing multi-hop remediation'

new_home other-link
OTHER_TARGET=$HOME_DIR/other-target
mkdir -p "$(dirname "$DESTINATION")" "$OTHER_TARGET"
printf 'other target\n' >"$OTHER_TARGET/marker"
ln -s "$OTHER_TARGET" "$DESTINATION"
BEFORE_LINK=$(readlink "$DESTINATION")
assert_refused_unchanged
[ "$(readlink "$DESTINATION")" = "$BEFORE_LINK" ] || fail 'other symlink changed'

new_home unsearchable-target
UNSEARCHABLE=$HOME_DIR/unsearchable
mkdir -p "$(dirname "$DESTINATION")" "$UNSEARCHABLE"
printf 'protected target\n' >"$UNSEARCHABLE/target"
ln -s "$UNSEARCHABLE/target" "$DESTINATION"
BEFORE_LINK=$(readlink "$DESTINATION")
if [ "$(id -u)" -eq 0 ]; then
  if command -v runuser >/dev/null 2>&1 && id nobody >/dev/null 2>&1; then
    UNPRIV_CHECKOUT=$TMP_ROOT/unprivileged-checkout
    mkdir -p "$UNPRIV_CHECKOUT"
    cp "$INSTALLER" "$UNPRIV_CHECKOUT/"
    chmod 755 "$TMP_ROOT" "$HOME_DIR" "$HOME_DIR/outside" "$(dirname "$DESTINATION")" "$UNPRIV_CHECKOUT"
    chmod 000 "$UNSEARCHABLE"
    if OUTPUT=$(runuser -u nobody -- env HOME="$HOME_DIR" "$UNPRIV_CHECKOUT/install.sh" 2>&1); then
      chmod 700 "$UNSEARCHABLE"
      fail 'unsearchable target was unexpectedly accepted as an unprivileged user'
    fi
    chmod 700 "$UNSEARCHABLE"
    printf '%s\n' "$OUTPUT" | grep -Fq "Refusing to replace conflicting path: $DESTINATION" || fail 'unprivileged installer did not reach unsearchable-target refusal'
    [ "$(readlink "$DESTINATION")" = "$BEFORE_LINK" ] || fail 'unsearchable symlink changed'
    if printf '%s\n' "$OUTPUT" | grep -Fq "rm '$DESTINATION'"; then
      fail 'unsearchable target was misclassified as broken'
    fi
  else
    fail 'root test run requires runuser and the nobody identity for unsearchable-target coverage'
  fi
else
  chmod 000 "$UNSEARCHABLE"
  if [ -x "$UNSEARCHABLE" ]; then
    printf 'SKIP: could not make unsearchable-target fixture inaccessible\n'
  else
    chmod 700 "$UNSEARCHABLE"
    snapshot_fixture "$HOME_DIR/.snapshot-before"
    chmod 000 "$UNSEARCHABLE"
    if OUTPUT=$(run_from_outside 2>&1); then
      fail 'unsearchable target was unexpectedly accepted'
    fi
    chmod 700 "$UNSEARCHABLE"
    snapshot_fixture "$HOME_DIR/.snapshot-after"
    cmp "$HOME_DIR/.snapshot-before" "$HOME_DIR/.snapshot-after" || fail 'unsearchable fixture changed'
    [ "$(readlink "$DESTINATION")" = "$BEFORE_LINK" ] || fail 'unsearchable symlink changed'
    if printf '%s\n' "$OUTPUT" | grep -Fq "rm '$DESTINATION'"; then
      fail 'unsearchable target was misclassified as broken'
    fi
  fi
fi

new_home real-directory
mkdir -p "$DESTINATION"
printf 'directory content\n' >"$DESTINATION/marker"
assert_refused_unchanged

new_home real-file
mkdir -p "$(dirname "$DESTINATION")"
printf 'file content\n' >"$DESTINATION"
assert_refused_unchanged

new_home concurrent-create
mkdir -p "$(dirname "$DESTINATION")" "$HOME_DIR/foreign-directory"
CREATE_HOOK=$HOME_DIR/create-conflict
printf '%s\n' '#!/usr/bin/env bash' 'ln -s "$RC_TEST_FOREIGN_DIR" "$1"' >"$CREATE_HOOK"
chmod 755 "$CREATE_HOOK"
if OUTPUT=$(cd "$HOME_DIR/outside" && HOME="$HOME_DIR" RC_TEST_FOREIGN_DIR="$HOME_DIR/foreign-directory" RC_LAUNCHER_TEST_BEFORE_CREATE_HOOK="$CREATE_HOOK" "$INSTALLER" 2>&1); then
  fail 'concurrent destination creation was unexpectedly accepted'
fi
[ -L "$DESTINATION" ] || fail 'concurrent destination was changed'
[ "$(readlink "$DESTINATION")" = "$HOME_DIR/foreign-directory" ] || fail 'concurrent destination changed'
[ ! -e "$HOME_DIR/foreign-directory/rc-launcher" ] || fail 'nested repository link was created'

new_home symlinked-skills-directory
FOREIGN_SKILLS=$HOME_DIR/foreign-skills
mkdir -p "$HOME_DIR/.claude" "$FOREIGN_SKILLS"
ln -s "$FOREIGN_SKILLS" "$HOME_DIR/.claude/skills"
assert_refused_unchanged
[ ! -e "$FOREIGN_SKILLS/rc-launcher" ] || fail 'symlinked skills directory received a link'

new_home symlinked-claude-directory
FOREIGN_CLAUDE=$HOME_DIR/foreign-claude
mkdir -p "$FOREIGN_CLAUDE"
ln -s "$FOREIGN_CLAUDE" "$HOME_DIR/.claude"
assert_refused_unchanged
[ ! -e "$FOREIGN_CLAUDE/skills/rc-launcher" ] || fail 'symlinked Claude directory received a link'

new_home replaced-skills-directory
FOREIGN_SKILLS=$HOME_DIR/foreign-skills
mkdir -p "$FOREIGN_SKILLS"
PARENT_HOOK=$HOME_DIR/replace-skills-directory
printf '%s\n' '#!/usr/bin/env bash' 'rm -rf "$(dirname "$1")"' 'ln -s "$RC_TEST_FOREIGN_SKILLS" "$(dirname "$1")"' >"$PARENT_HOOK"
chmod 755 "$PARENT_HOOK"
if OUTPUT=$(cd "$HOME_DIR/outside" && HOME="$HOME_DIR" RC_TEST_FOREIGN_SKILLS="$FOREIGN_SKILLS" RC_LAUNCHER_TEST_BEFORE_CREATE_HOOK="$PARENT_HOOK" "$INSTALLER" 2>&1); then
  fail 'replaced skills directory was unexpectedly accepted'
fi
[ ! -e "$FOREIGN_SKILLS/rc-launcher" ] || fail 'replaced skills directory received a link'

new_home ln-wrapper-swaps-skills
FOREIGN_SKILLS=$HOME_DIR/foreign-skills
mkdir -p "$HOME_DIR/.claude/skills" "$FOREIGN_SKILLS" "$HOME_DIR/bin"
LN_WRAPPER=$HOME_DIR/bin/ln
printf '%s\n' '#!/usr/bin/env bash' \
  'rm -rf "$RC_TEST_HOME/.claude/skills"' \
  '/bin/ln -s "$RC_TEST_FOREIGN_SKILLS" "$RC_TEST_HOME/.claude/skills"' \
  'exit 0' >"$LN_WRAPPER"
chmod 755 "$LN_WRAPPER"
PUBLISH_HOOK=$HOME_DIR/publish-through-ln
printf '%s\n' '#!/usr/bin/env bash' 'ln ignored ignored' >"$PUBLISH_HOOK"
chmod 755 "$PUBLISH_HOOK"
if OUTPUT=$(cd "$HOME_DIR/outside" && HOME="$HOME_DIR" PATH="$HOME_DIR/bin:$PATH" RC_TEST_HOME="$HOME_DIR" RC_TEST_FOREIGN_SKILLS="$FOREIGN_SKILLS" RC_LAUNCHER_TEST_BEFORE_SECURE_CREATE_HOOK="$PUBLISH_HOOK" "$INSTALLER" 2>&1); then
  fail 'ln wrapper replacing skills directory was unexpectedly accepted'
fi
[ ! -e "$FOREIGN_SKILLS/rc-launcher" ] || fail 'ln wrapper wrote into foreign skills directory'

new_home swapped-home-directory
FOREIGN_HOME=$TMP_ROOT/foreign-home
mkdir -p "$FOREIGN_HOME"
HOME_SWAP_HOOK=$TMP_ROOT/swap-home-directory
printf '%s\n' '#!/usr/bin/env bash' 'rm -rf "$RC_TEST_HOME"' '/bin/ln -s "$RC_TEST_FOREIGN_HOME" "$RC_TEST_HOME"' >"$HOME_SWAP_HOOK"
chmod 755 "$HOME_SWAP_HOOK"
if OUTPUT=$(cd "$TMP_ROOT" && HOME="$HOME_DIR" RC_TEST_HOME="$HOME_DIR" RC_TEST_FOREIGN_HOME="$FOREIGN_HOME" RC_LAUNCHER_TEST_BEFORE_SECURE_CREATE_HOOK="$HOME_SWAP_HOOK" "$INSTALLER" 2>&1); then
  fail 'swapped HOME directory was unexpectedly accepted'
fi
[ ! -e "$FOREIGN_HOME/.claude/skills/rc-launcher" ] || fail 'swapped HOME wrote into foreign tree'

new_home secure-create-conflict
FOREIGN_TARGET=$HOME_DIR/foreign-target
mkdir -p "$FOREIGN_TARGET"
SECURE_CREATE_HOOK=$HOME_DIR/secure-create-conflict
printf '%s\n' '#!/usr/bin/env bash' 'ln -s "$RC_TEST_FOREIGN_TARGET" "$1"' >"$SECURE_CREATE_HOOK"
chmod 755 "$SECURE_CREATE_HOOK"
if OUTPUT=$(cd "$HOME_DIR/outside" && HOME="$HOME_DIR" RC_TEST_FOREIGN_TARGET="$FOREIGN_TARGET" RC_LAUNCHER_TEST_BEFORE_SECURE_CREATE_HOOK="$SECURE_CREATE_HOOK" "$INSTALLER" 2>&1); then
  fail 'secure-create conflict was unexpectedly accepted'
fi
[ -L "$DESTINATION" ] || fail 'secure-create conflict did not retain competing link'
[ "$(readlink "$DESTINATION")" = "$FOREIGN_TARGET" ] || fail 'secure-create conflict changed competing link'
[ ! -e "$FOREIGN_TARGET/rc-launcher" ] || fail 'secure-create conflict wrote into foreign target'

new_home replacement-survives-postcondition
mkdir -p "$HOME_DIR/.claude/skills"
REPLACEMENT_HOOK=$HOME_DIR/replacement-hook
printf '%s\n' '#!/usr/bin/env bash' 'rm "$1"' 'printf "foreign file\\n" >"$1"' >"$REPLACEMENT_HOOK"
chmod 755 "$REPLACEMENT_HOOK"
if OUTPUT=$(cd "$HOME_DIR/outside" && HOME="$HOME_DIR" RC_LAUNCHER_TEST_AFTER_PUBLISH_HOOK="$REPLACEMENT_HOOK" "$INSTALLER" 2>&1); then
  fail 'postcondition replacement was unexpectedly accepted'
fi
[ -f "$DESTINATION" ] || fail 'replacement file did not survive postcondition failure'
[ "$(cat "$DESTINATION")" = 'foreign file' ] || fail 'replacement file was changed'

new_home failed-create-no-staging-artifacts
if OUTPUT=$(cd "$HOME_DIR/outside" && HOME="$HOME_DIR" RC_LAUNCHER_TEST_FORCE_POSTCONDITION_FAILURE=1 "$INSTALLER" 2>&1); then
  fail 'forced secure-create failure was unexpectedly accepted'
fi
[ ! -e "$DESTINATION" ] && [ ! -L "$DESTINATION" ] || fail 'failed secure create left an installer link'
if find "$HOME_DIR/.claude/skills" -maxdepth 1 -name '.rc-launcher-install-*' -print | grep -q .; then
  fail 'failed secure create left a staging artifact'
fi

new_home signal-cancellation
SIGNAL_HOOK=$HOME_DIR/send-term
printf '%s\n' '#!/usr/bin/env bash' 'kill -TERM "$RC_LAUNCHER_TEST_INSTALLER_PID"' 'sleep 1' >"$SIGNAL_HOOK"
chmod 755 "$SIGNAL_HOOK"
if OUTPUT=$(cd "$HOME_DIR/outside" && HOME="$HOME_DIR" RC_LAUNCHER_TEST_BEFORE_SYMLINK_HOOK="$SIGNAL_HOOK" bash -c 'bash "$1"; status=$?; exit "$status"' _ "$INSTALLER" 2>&1); then
  fail 'TERM immediately before publication was unexpectedly accepted'
fi
[ ! -e "$DESTINATION" ] && [ ! -L "$DESTINATION" ] || fail 'TERM immediately before publication created a destination'
printf '%s\n' "$OUTPUT" | grep -q 'cancelled before publication' || fail 'TERM did not reach helper cancellation protocol'

new_home helper-substitution-is-ignored
CHECKOUT=$TMP_ROOT/embedded-helper-checkout
mkdir -p "$CHECKOUT" "$HOME_DIR/outside"
cp "$INSTALLER" "$CHECKOUT/install.sh"
chmod 755 "$CHECKOUT/install.sh"
FAKE_HELPER=$CHECKOUT/install-secure-link.py
printf '%s\n' '#!/usr/bin/env bash' 'touch "$RC_TEST_HELPER_MARKER"' >"$FAKE_HELPER"
chmod 755 "$FAKE_HELPER"
SUBSTITUTION_HOOK=$HOME_DIR/replace-helper
printf '%s\n' '#!/usr/bin/env bash' 'printf "#!/usr/bin/env bash\\ntouch \\"$RC_TEST_HELPER_MARKER\\"\\n" >"$RC_TEST_FAKE_HELPER"' >"$SUBSTITUTION_HOOK"
chmod 755 "$SUBSTITUTION_HOOK"
HELPER_MARKER=$HOME_DIR/helper-executed
OUTPUT=$(cd "$HOME_DIR/outside" && HOME="$HOME_DIR" RC_TEST_FAKE_HELPER="$FAKE_HELPER" RC_TEST_HELPER_MARKER="$HELPER_MARKER" RC_LAUNCHER_TEST_BEFORE_SECURE_CREATE_HOOK="$SUBSTITUTION_HOOK" "$CHECKOUT/install.sh")
[ ! -e "$HELPER_MARKER" ] || fail 'substituted helper pathname was executed'
[ -L "$DESTINATION" ] || fail 'embedded-helper checkout did not install'

new_home postcondition-cleanup
if OUTPUT=$(cd "$HOME_DIR/outside" && HOME="$HOME_DIR" RC_LAUNCHER_TEST_FORCE_POSTCONDITION_FAILURE=1 "$INSTALLER" 2>&1); then
  fail 'forced postcondition failure was unexpectedly accepted'
fi
[ ! -e "$DESTINATION" ] && [ ! -L "$DESTINATION" ] || fail 'failed postcondition left an installer link'

new_home checkout-link
run_via_checkout_link >/dev/null
assert_points_to_repo

printf 'install smoke tests passed\n'
