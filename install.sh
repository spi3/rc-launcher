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
# The source basename is '.', which already exists in any directory that
# appears at DESTINATION. This makes ln fail instead of creating a nested link.
CREATED_TARGET=$REPO_ROOT/.
if ! ln -s "$CREATED_TARGET" "$DESTINATION"; then
  printf 'Refusing to install at %s because the destination could not be created.\n' "$DESTINATION" >&2
  exit 1
fi
CURRENT_TARGET=$(readlink "$DESTINATION" 2>/dev/null || true)
if [ -n "${RC_LAUNCHER_TEST_FORCE_POSTCONDITION_FAILURE:-}" ] || \
  [ "$CURRENT_TARGET" != "$CREATED_TARGET" ] || \
  [ "$(cd -P "$DESTINATION" 2>/dev/null && pwd)" != "$REPO_ROOT" ]; then
  if [ "$CURRENT_TARGET" = "$CREATED_TARGET" ]; then
    rm "$DESTINATION" || true
  fi
  printf 'Refusing to install at %s because the destination changed during creation.\n' "$DESTINATION" >&2
  exit 1
fi
printf 'Installed rc-launcher at %s; updates propagate via git pull.\n' "$DESTINATION"
