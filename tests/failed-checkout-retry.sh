#!/usr/bin/env bash
# Regression: a failed plugin clone must not leave PYENV_ROOT behind, and a
# later run must be able to install. A root that already exists is left alone.

set -eu

installer=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)/bin/pyenv-installer

die() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

assert_eq() {
  if [ "$1" != "$2" ]; then
    die "$3: expected [$2], got [$1]"
  fi
}

no_stage_left() {
  local parent=$1
  local left
  left=$(find "$parent" -maxdepth 1 -name '.pyenv-install.*' -print)
  if [ -n "$left" ]; then
    die "staging directory left behind under $parent: $left"
  fi
}

# Fake git. INSTALL_MODE=fail-doctor fails the second clone. Anything else
# records the clone URL under the destination and succeeds.
install_with_git() {
  local root=$1
  local mode=$2
  (
    if [ -n "$root" ]; then
      export PYENV_ROOT=$root
    else
      unset PYENV_ROOT
    fi
    export INSTALL_MODE=$mode
    unset USE_SSH
    git() {
      if [ "$1" = "-C" ]; then
        return 0
      fi
      local url dest
      dest=${*: -1}
      url=${*: -2:1}
      case $url in
        *.git) ;;
        *)
          printf 'unexpected git invocation: %s\n' "$*" >&2
          return 99
          ;;
      esac
      if [ "$INSTALL_MODE" = "fail-if-called" ]; then
        printf 'git should not be called: %s\n' "$*" >&2
        return 99
      fi
      # Match git clone: an existing file, symlink, or non-empty directory is an error.
      if [ -e "$dest" ] && [ ! -d "$dest" ]; then
        printf 'fatal: destination path %s already exists\n' "$dest" >&2
        return 128
      fi
      if [ -d "$dest" ] && [ -n "$(ls -A "$dest")" ]; then
        printf 'fatal: destination path %s already exists and is not an empty directory\n' "$dest" >&2
        return 128
      fi
      if [ "$INSTALL_MODE" = "fail-doctor" ]; then
        case $url in
          *pyenv-doctor.git*)
            echo 'fatal: SSL connection timeout' >&2
            return 128
            ;;
        esac
      fi
      if [ "$INSTALL_MODE" = "appear-late" ]; then
        case $url in
          *pyenv-virtualenv.git*)
            mkdir -p "$PYENV_ROOT/user-data"
            echo keep > "$PYENV_ROOT/user-data/marker"
            ;;
        esac
      fi
      mkdir -p "$dest/bin" "$dest/plugins"
      printf '%s\n' "$url" > "$dest/cloned-from"
      return 0
    }
    export -f git
    bash "$installer"
  )
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Existing directory is refused before any clone, and its contents stay.
mkdir -p "$tmp/existing/pyenv/keep"
echo marker > "$tmp/existing/pyenv/keep/file"
stderr=$(mktemp)
set +e
install_with_git "$tmp/existing/pyenv" "fail-if-called" 2>"$stderr"
status=$?
set -e
assert_eq "$status" 1 "pre-existing root status"
if ! grep -q "Can not proceed with installation" "$stderr"; then
  die "pre-existing root did not warn"
fi
if [ ! -f "$tmp/existing/pyenv/keep/file" ]; then
  die "pre-existing root was removed"
fi
no_stage_left "$tmp/existing"
echo "ok: existing root is refused"

# A file at PYENV_ROOT must not be replaced by the staged tree.
echo 'not a pyenv root' > "$tmp/existing-file"
set +e
install_with_git "$tmp/existing-file" "success" 2>"$stderr"
status=$?
set -e
assert_eq "$status" 1 "existing file status"
if ! grep -q "Can not proceed with installation" "$stderr"; then
  die "existing file was not refused"
fi
assert_eq "$(cat "$tmp/existing-file")" "not a pyenv root" "existing file contents"
no_stage_left "$(dirname "$tmp/existing-file")"
echo "ok: existing file is not overwritten"

# Second clone fails. The final path stays absent, including on a retry
# that hits the same failure. Neither attempt may ask the user to delete it.
mkdir -p "$tmp/retry" "$tmp/late"
for attempt in 1 2; do
  set +e
  install_with_git "$tmp/retry/pyenv" "fail-doctor" >"$stderr" 2>&1
  status=$?
  set -e
  assert_eq "$status" 255 "failed doctor attempt $attempt"
  if [ -e "$tmp/retry/pyenv" ]; then
    die "partial root left after attempt $attempt"
  fi
  if grep -q "Can not proceed with installation" "$stderr"; then
    die "attempt $attempt refused an empty target"
  fi
  no_stage_left "$tmp/retry"
done
echo "ok: failed doctor clone can be retried"

# The retry that actually finishes publishes every plugin under PYENV_ROOT.
set +e
install_with_git "$tmp/retry/pyenv" "success" 2>"$stderr"
status=$?
set -e
assert_eq "$status" 0 "successful retry"
for plugin in pyenv-doctor pyenv-update pyenv-virtualenv; do
  if ! grep -q "$plugin.git" "$tmp/retry/pyenv/plugins/$plugin/cloned-from"; then
    die "missing $plugin checkout after retry"
  fi
done
if ! grep -q '/pyenv.git' "$tmp/retry/pyenv/cloned-from"; then
  die "missing pyenv checkout after retry"
fi
no_stage_left "$tmp/retry"
echo "ok: retry after a failed clone installs"

# The staging path and the final move have to survive spaces in PYENV_ROOT.
mkdir -p "$tmp/path with space"
set +e
install_with_git "$tmp/path with space/pyenv root" "success" >"$stderr" 2>&1
status=$?
set -e
assert_eq "$status" 0 "spaced path status"
if ! grep -q '/pyenv.git' "$tmp/path with space/pyenv root/cloned-from"; then
  die "spaced path did not publish pyenv"
fi
if ! grep -q 'pyenv-doctor.git' "$tmp/path with space/pyenv root/plugins/pyenv-doctor/cloned-from"; then
  die "spaced path did not publish doctor"
fi
no_stage_left "$tmp/path with space"
echo "ok: paths with spaces"

# A root created while clones are in flight is not replaced.
set +e
install_with_git "$tmp/late/pyenv" "appear-late" 2>"$stderr"
status=$?
set -e
assert_eq "$status" 1 "late root status"
if [ ! -f "$tmp/late/pyenv/user-data/marker" ]; then
  die "root that appeared during install was not kept"
fi
if [ -e "$tmp/late/pyenv/plugins" ] || [ -e "$tmp/late/pyenv/cloned-from" ]; then
  die "staged tree was moved onto an existing root"
fi
no_stage_left "$tmp/late"
echo "ok: root that appears during clone is kept"

# Default location is $HOME/.pyenv when PYENV_ROOT is unset.
home=$tmp/home-default
mkdir -p "$home"
(
  export HOME=$home
  unset PYENV_ROOT
  unset USE_SSH
  export INSTALL_MODE=success
  git() {
    if [ "$1" = "-C" ]; then
      return 0
    fi
    local url dest
    dest=${*: -1}
    url=${*: -2:1}
    mkdir -p "$dest/bin" "$dest/plugins"
    printf '%s\n' "$url" > "$dest/cloned-from"
  }
  export -f git
  bash "$installer" >"$stderr" 2>&1
)
if ! grep -q '/pyenv.git' "$home/.pyenv/cloned-from"; then
  die "default HOME install did not publish pyenv"
fi
if ! grep -q 'pyenv-virtualenv.git' "$home/.pyenv/plugins/pyenv-virtualenv/cloned-from"; then
  die "default HOME install did not publish virtualenv"
fi
no_stage_left "$home"
echo "ok: default HOME install uses a staging directory"

echo "all passed"
