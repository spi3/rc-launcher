#!/usr/bin/env bash
# Install this checkout as a Claude Code skill.

set -e

SOURCE=${BASH_SOURCE[0]}
while [ -h "$SOURCE" ]; do
  SOURCE_DIR=$(cd -P "$(dirname "$SOURCE")" && pwd)
  SOURCE=$(readlink "$SOURCE")
  case $SOURCE in
    /*) ;;
    *) SOURCE=$SOURCE_DIR/$SOURCE ;;
  esac
done
REPO_ROOT=$(cd -P "$(dirname "$SOURCE")" && pwd)

: "${HOME:?HOME must be set}"
HELPER_PID=
HELPER_STATUS=
handle_signal() {
  SIGNAL_STATUS=$1
  # A helper that has reported success owns a published link; finish with the
  # normal success path rather than turning that committed install into a
  # cancellation failure.
  if [ "$HELPER_STATUS" = 0 ]; then
    return
  fi
  if [ -n "$HELPER_PID" ]; then
    kill -TERM "$HELPER_PID" 2>/dev/null || true
    if wait "$HELPER_PID"; then
      HELPER_STATUS=0
    else
      HELPER_STATUS=$?
    fi
    HELPER_PID=
    return
  fi
  exit "$SIGNAL_STATUS"
}
trap 'handle_signal 129' HUP
trap 'handle_signal 130' INT
trap 'handle_signal 143' TERM
CLAUDE_DIR=$HOME/.claude
SKILLS_DIR=$CLAUDE_DIR/skills
DESTINATION=$SKILLS_DIR/rc-launcher

if [ -L "$CLAUDE_DIR" ] || [ -L "$SKILLS_DIR" ]; then
  printf 'Refusing to use symlinked installation directory: %s\n' "$SKILLS_DIR" >&2
  exit 1
fi

prepare_real_directory() {
  DIRECTORY=$1
  if [ -L "$DIRECTORY" ]; then
    printf 'Refusing to use symlinked installation directory: %s\n' "$DIRECTORY" >&2
    return 1
  fi
  if [ -e "$DIRECTORY" ]; then
    if [ ! -d "$DIRECTORY" ]; then
      printf 'Refusing to use non-directory installation path: %s\n' "$DIRECTORY" >&2
      return 1
    fi
  elif ! mkdir "$DIRECTORY"; then
    printf 'Could not create installation directory: %s\n' "$DIRECTORY" >&2
    return 1
  fi
  if [ -L "$DIRECTORY" ] || [ ! -d "$DIRECTORY" ]; then
    printf 'Refusing to use changed installation directory: %s\n' "$DIRECTORY" >&2
    return 1
  fi
}

prepare_skill_directory() {
  prepare_real_directory "$CLAUDE_DIR" && prepare_real_directory "$SKILLS_DIR"
}

path_is_proven_missing() {
  TARGET_PATH=$1
  while :; do
    if [ -e "$TARGET_PATH" ]; then
      return 1
    fi

    TARGET_PARENT=$(dirname "$TARGET_PATH")
    [ "$TARGET_PARENT" = "$TARGET_PATH" ] && return 1
    if [ -e "$TARGET_PARENT" ]; then
      [ -d "$TARGET_PARENT" ] && [ -x "$TARGET_PARENT" ] || return 1
      return 0
    fi
    [ -L "$TARGET_PARENT" ] && return 1
    TARGET_PATH=$TARGET_PARENT
  done
}

link_target_is_proven_missing() {
  CURRENT_LINK=$DESTINATION
  HOPS=0
  while [ "$HOPS" -lt 40 ]; do
    INDEX=0
    while [ "$INDEX" -lt "$HOPS" ]; do
      [ "${SEEN_LINKS[$INDEX]}" = "$CURRENT_LINK" ] && return 1
      INDEX=$((INDEX + 1))
    done
    SEEN_LINKS[$HOPS]=$CURRENT_LINK

    LINK_TARGET=$(readlink "$CURRENT_LINK") || return 1
    case $LINK_TARGET in
      /*) TARGET_PATH=$LINK_TARGET ;;
      *) TARGET_PATH=$(dirname "$CURRENT_LINK")/$LINK_TARGET ;;
    esac
    if [ -L "$TARGET_PATH" ]; then
      CURRENT_LINK=$TARGET_PATH
      HOPS=$((HOPS + 1))
      continue
    fi
    path_is_proven_missing "$TARGET_PATH"
    return
  done
  return 1
}

if [ -L "$DESTINATION" ]; then
  if [ -e "$DESTINATION" ]; then
    DESTINATION_ROOT=$(cd -P "$DESTINATION" 2>/dev/null && pwd) || {
      printf 'Refusing to replace conflicting path: %s\n' "$DESTINATION" >&2
      exit 1
    }
    if [ "$DESTINATION_ROOT" = "$REPO_ROOT" ]; then
      printf 'rc-launcher is already installed at %s\n' "$DESTINATION"
      exit 0
    fi
    printf 'Refusing to replace conflicting path: %s\n' "$DESTINATION" >&2
    exit 1
  fi

  if link_target_is_proven_missing; then
    printf "Refusing to replace broken symlink: %s. Remove it with: rm '%s' then rerun install.sh\n" \
      "$DESTINATION" "$DESTINATION" >&2
  else
    printf 'Refusing to replace conflicting path: %s\n' "$DESTINATION" >&2
  fi
  exit 1
elif [ -e "$DESTINATION" ]; then
  printf 'Refusing to replace conflicting path: %s\n' "$DESTINATION" >&2
  exit 1
fi

prepare_skill_directory || exit 1
if [ -n "${RC_LAUNCHER_TEST_BEFORE_CREATE_HOOK:-}" ]; then
  "$RC_LAUNCHER_TEST_BEFORE_CREATE_HOOK" "$DESTINATION"
fi
prepare_skill_directory || exit 1
# Test-only seam for the final validation/create race. Production creation is
# immediately below through the helper's pinned directory descriptor.
if [ -n "${RC_LAUNCHER_TEST_BEFORE_SECURE_CREATE_HOOK:-}" ]; then
  "$RC_LAUNCHER_TEST_BEFORE_SECURE_CREATE_HOOK" "$DESTINATION"
fi
# Bash pathname operations cannot bind the create to the validated skills
# directory. Feed the embedded helper to Python over stdin: it is content-bound
# to this already-running script, never reopened through a helper pathname.
if ! command -v python3 >/dev/null 2>&1; then
  printf 'python3 is required for secure installation; refusing unsafe fallback.\n' >&2
  exit 1
fi
CREATED_TARGET=$REPO_ROOT/.
RC_LAUNCHER_TEST_INSTALLER_PID=$$
export RC_LAUNCHER_TEST_INSTALLER_PID
python3 - "$HOME" "$CREATED_TARGET" <<'PY' &
# BEGIN EMBEDDED SECURE LINK HELPER
import errno
import os
import signal
import subprocess
import sys


def refuse(message):
    print(message, file=sys.stderr)
    raise SystemExit(1)


def open_directory_path(path):
    if not os.path.isabs(path):
        refuse("Refusing non-absolute HOME for secure installation")
    fd = os.open("/", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        for component in os.path.normpath(path).split("/"):
            if not component:
                continue
            next_fd = os.open(
                component,
                os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC,
                dir_fd=fd,
            )
            os.close(fd)
            fd = next_fd
        return fd
    except BaseException:
        os.close(fd)
        raise


def open_or_create_directory(parent_fd, name):
    try:
        os.mkdir(name, 0o700, dir_fd=parent_fd)
    except FileExistsError:
        pass
    except OSError as error:
        refuse("Could not create installation directory: " + os.strerror(error.errno))
    try:
        return os.open(
            name,
            os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC,
            dir_fd=parent_fd,
        )
    except OSError as error:
        refuse("Refusing to use changed or symlinked installation directory: " + os.strerror(error.errno))


def exists(directory_fd, name):
    try:
        os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
        return True
    except FileNotFoundError:
        return False
    except OSError as error:
        refuse("Could not inspect installation destination: " + os.strerror(error.errno))


def main(home, target):
    cancelled = [False]

    def request_cancel(_signum, _frame):
        cancelled[0] = True

    signal.signal(signal.SIGTERM, request_cancel)
    signal.signal(signal.SIGHUP, request_cancel)
    signal.signal(signal.SIGINT, request_cancel)
    try:
        home_fd = open_directory_path(home)
    except OSError as error:
        refuse("Could not open HOME for secure installation: " + os.strerror(error.errno))
    try:
        claude_fd = open_or_create_directory(home_fd, ".claude")
        try:
            skills_fd = open_or_create_directory(claude_fd, "skills")
            try:
                if exists(skills_fd, "rc-launcher"):
                    refuse("Refusing to replace conflicting path: " + home + "/.claude/skills/rc-launcher")
                if os.environ.get("RC_LAUNCHER_TEST_FORCE_POSTCONDITION_FAILURE"):
                    refuse("Refusing to install because the destination changed during creation")
                hook = os.environ.get("RC_LAUNCHER_TEST_BEFORE_SYMLINK_HOOK")
                if hook:
                    subprocess.run([hook], check=True)
                if cancelled[0]:
                    refuse("Secure installation cancelled before publication")
                try:
                    os.symlink(target, "rc-launcher", dir_fd=skills_fd)
                except FileExistsError:
                    refuse("Refusing to install because the destination changed during creation")
                except OSError as error:
                    refuse("Could not create secure installation link: " + os.strerror(error.errno))
            finally:
                os.close(skills_fd)
        finally:
            os.close(claude_fd)
    finally:
        os.close(home_fd)


if len(sys.argv) != 3:
    refuse("usage: embedded-secure-link HOME TARGET")
main(sys.argv[1], sys.argv[2])
# END EMBEDDED SECURE LINK HELPER
PY
HELPER_PID=$!
if [ -z "$HELPER_STATUS" ]; then
  if wait "$HELPER_PID"; then
    HELPER_STATUS=0
  else
    HELPER_STATUS=$?
  fi
fi
HELPER_PID=
if [ "$HELPER_STATUS" -ne 0 ]; then
  printf 'Refusing to install at %s because the destination changed during creation.\n' "$DESTINATION" >&2
  exit 1
fi
if [ -n "${RC_LAUNCHER_TEST_AFTER_PUBLISH_HOOK:-}" ]; then
  "$RC_LAUNCHER_TEST_AFTER_PUBLISH_HOOK" "$DESTINATION"
fi
CURRENT_TARGET=$(readlink "$DESTINATION" 2>/dev/null || true)
if [ -n "${RC_LAUNCHER_TEST_FORCE_POSTCONDITION_FAILURE:-}" ] || \
  [ "$CURRENT_TARGET" != "$CREATED_TARGET" ] || \
  [ "$(cd -P "$DESTINATION" 2>/dev/null && pwd)" != "$REPO_ROOT" ]; then
  # The helper has already published a verified link. Do not attempt
  # pathname cleanup here: a concurrent replacement must never be removed.
  printf 'Refusing to install at %s because the destination changed during creation.\n' "$DESTINATION" >&2
  exit 1
fi
printf 'Installed rc-launcher at %s; updates propagate via git pull.\n' "$DESTINATION"
