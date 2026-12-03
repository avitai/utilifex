# shellcheck shell=bash
#
# tests/_helpers.bash: common bats test setup.
#
# Usage in a test file:
#   load '../_helpers.bash'   # adjust path as needed
#   setup() { utilifex_test_setup; }
#   teardown() { utilifex_test_teardown; }

# Resolve repo root from this file's location.
UTILIFEX_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UTILIFEX_LIB_BASH="$UTILIFEX_REPO_ROOT/lib/bash"
# UTILIFEX_LIB_BASH stays out of the environment: a script under test must find lib/bash/
# from its own location, as it does for a user.
export UTILIFEX_REPO_ROOT

# A test that hangs fails instead of hanging the suite (man 7 bats, bats-core 1.10.0:
# "BATS_TEST_TIMEOUT is the number of seconds after which a test (including setup) will be
# aborted and marked as failed"). Set here, where every test file loads it before its tests
# run. 60 s is about ten times the slowest test, 4.2 s, rounded up to a whole minute; the
# environment may give another limit.
: "${BATS_TEST_TIMEOUT:=60}"
export BATS_TEST_TIMEOUT

utilifex_test_setup() {
  # The physical path: on macOS the temporary directory is /var/folders/..., a symbolic link to
  # /private/var/folders/..., and a script that resolves a path prints the /private form.
  TEST_TMPDIR="$(cd "$(mktemp -d -t utilifex-bats.XXXXXX)" && pwd -P)"
  export TEST_TMPDIR
  cd "$TEST_TMPDIR" || exit 2
  # Quiet logs in tests by default; individual tests may override.
  export UTILIFEX_LOG_LEVEL=ERROR
  export DRY_RUN=0
  # Logs go under $XDG_STATE_HOME, so a test run writes none in the clone or the home directory.
  export XDG_STATE_HOME="$TEST_TMPDIR/state"
  # Caches (ultra-copy's chunk lists) under $XDG_CACHE_HOME, likewise never in the home directory.
  export XDG_CACHE_HOME="$TEST_TMPDIR/cache"
  unset UTILIFEX_LOG_FILE UTILIFEX_LOG_DIR LOG_FILE LOG_DIR JSON_REPORT_PATH || true
}

utilifex_test_teardown() {
  if [[ -n ${TEST_TMPDIR:-} && -d $TEST_TMPDIR ]]; then
    rm -rf "$TEST_TMPDIR"
  fi
}

# utilifex_check_prerequisites SUITE: 0 when this machine has every development prerequisite
# the SUITE's tests drive on this platform (DEVELOPMENT_PREREQUISITES in src/utilifex/deps.py),
# checked by the code `make setup-check` runs, in the project's environment; otherwise 1, having
# printed each one missing with the command that installs it. bats can be started by a bash
# older than 4.3 (it needs 3.2), so this is plain bash and runs no command before the check's.
utilifex_check_prerequisites() {
  local python="$UTILIFEX_REPO_ROOT/.venv/bin/python"
  if [[ ! -x $python ]]; then
    printf '%s\n' "MISSING  the project's environment, $python, which runs the check:" \
      "         make venv install-dev, then make setup-check (docs/development/contributing.md)"
    return 1
  fi
  "$python" "$UTILIFEX_REPO_ROOT/bin/check-deps" --setup --suite "$1"
}

# Skip a test of behaviour only Linux has. The scripts it covers refuse to run elsewhere.
linux_only() {
  [[ "$(uname -s)" == "Linux" ]] || skip "Linux only"
}

# Stand-ins: commands placed first on PATH that record how a script called them. None of them
# runs or needs the real tool, so a test means the same on a machine that lacks it.

# stand_in NAME [BODY]: an executable NAME in $TEST_TMPDIR/bin, run by the bash running the
# tests, that appends each argument of every call, one per line and then a "--end--" line, to
# $TEST_TMPDIR/NAME.argv (removed when the stand-in is written, so it exists only once NAME has
# run), then runs BODY (default: exit 0). Put $TEST_TMPDIR/bin first on PATH to use it.
stand_in() {
  local name="$1" body="${2:-exit 0}"
  mkdir -p "$TEST_TMPDIR/bin"
  rm -f "$TEST_TMPDIR/$name.argv"
  {
    printf '#!%s\n' "$BASH"
    printf 'printf '\''%%s\\n'\'' "$@" --end-- >>%q\n' "$TEST_TMPDIR/$name.argv"
    printf '%s\n' "$body"
  } >"$TEST_TMPDIR/bin/$name"
  chmod +x "$TEST_TMPDIR/bin/$name"
}

# stand_in_bsd_chmod: a chmod(1) that reads its arguments as macOS's does, then runs the real
# one. BSD utilities read options with getopt(3), which "When all options have been processed
# (i.e., up to the first non-option argument) ... returns -1" and does not permute argv (macOS
# getopt(3)); macOS chmod(1)'s synopsis is "chmod [-fhv] [-R [-H | -L | -P]] mode file ...". So
# a `--` after the mode is a file named "--": "chmod: --: No such file or directory", exit 1, as
# the macOS CI runner printed for `chmod +x -- FILE`. GNU chmod permutes and accepts it.
stand_in_bsd_chmod() {
  local real
  real="$(command -v chmod)"
  stand_in chmod "$(printf '%s\n' \
    'args=("$@") i=0' \
    'while ((i < ${#args[@]})) && [[ ${args[i]} == -?* && ${args[i]} != -- ]]; do i=$((i + 1)); done' \
    '[[ ${args[i]:-} != -- ]] || i=$((i + 1))' \
    'for word in "${args[@]:i+1}"; do' \
    '  if [[ $word == -- || ! -e $word ]]; then' \
    '    printf "chmod: %s: No such file or directory\n" "$word" >&2' \
    '    exit 1' \
    '  fi' \
    'done' \
    "exec $(printf '%q' "$real") \"\${args[@]:i}\"")"
}

# stand_in_timeout: a timeout(1) that records its arguments and runs `timeout SECONDS CMD...` as
# CMD... with no limit. macOS has no timeout(1), and a script falls back to another tool
# without it, so a test that means to exercise the timeout(1) path writes this one.
stand_in_timeout() {
  stand_in timeout 'shift
exec "$@"'
}

# argv_count NAME: how many times the stand-in NAME ran.
argv_count() {
  local n=0 line
  if [[ -f $TEST_TMPDIR/$1.argv ]]; then
    while IFS= read -r line; do
      [[ $line != --end-- ]] || n=$((n + 1))
    done <"$TEST_TMPDIR/$1.argv"
  fi
  printf '%s\n' "$n"
}

# system_dirs: the directories a restricted PATH keeps after the test's own: that of the bash
# running the tests first, then /usr/bin and /bin. On macOS /bin/bash is bash 3.2, which the
# library refuses, and `#!/usr/bin/env bash` would find it first without the leading directory.
system_dirs() {
  printf '%s:/usr/bin:/bin\n' "${BASH%/*}"
}

# STANDIN_BASE_TOOLS: what the scripts and lib/bash use besides the tools under test
# (report_emit needs mktemp, chmod and mv, and stat to keep the mode of a report it replaces;
# collect_files needs find and sort).
STANDIN_BASE_TOOLS=(basename cat chmod date dirname find hostname mkdir mktemp mv rm sed sort stat uname)

# system_path TOOL...: $TEST_TMPDIR/sys holding the bash running the tests, the base tools and
# the named tools only, for a PATH without any other command.
system_path() {
  local tool
  mkdir -p "$TEST_TMPDIR/sys"
  [[ -e $TEST_TMPDIR/sys/bash ]] || ln -s "$BASH" "$TEST_TMPDIR/sys/bash"
  for tool in "${STANDIN_BASE_TOOLS[@]}" "$@"; do
    [[ -e $TEST_TMPDIR/sys/$tool ]] || ln -s "$(command -v "$tool")" "$TEST_TMPDIR/sys/$tool"
  done
}

source_lib() {
  # shellcheck source=/dev/null
  . "$UTILIFEX_LIB_BASH/$1"
}

source_all() {
  source_lib portable.sh
  source_lib log.sh
  source_lib traps.sh
  source_lib dryrun.sh
  source_lib json.sh
  source_lib args.sh
  source_lib targets.sh
}

# Fail-fast assertion helpers: bats has its own, but these are nicer for inline use.
assert_equal() {
  local actual="$1" expected="$2"
  if [[ $actual != "$expected" ]]; then
    printf 'assert_equal failed:\n  expected: %s\n  actual:   %s\n' "$expected" "$actual" >&2
    return 1
  fi
}

assert_contains() {
  local haystack="$1" needle="$2"
  if [[ $haystack != *"$needle"* ]]; then
    printf 'assert_contains failed:\n  haystack: %s\n  needle:   %s\n' "$haystack" "$needle" >&2
    return 1
  fi
}

assert_file_exists() {
  if [[ ! -f $1 ]]; then
    printf 'assert_file_exists failed: %s\n' "$1" >&2
    return 1
  fi
}

# tree_snapshot DIR: one line per entry under DIR, DIR itself included, sorted: the path
# relative to DIR (shell-quoted, so a name holding a newline stays one line), its type, and for
# a regular file its size and mode, for a directory its mode, for a symbolic link its target.
# No times: a test never reads a clock. Two snapshots taken before and after a run are equal
# when the run created, removed, resized, re-moded and re-linked nothing under DIR (a rewrite
# that keeps the size is not seen: compare contents where that matters). The mode is read with
# GNU or BSD stat, chosen by the system as portable.sh's file_mode does.
tree_snapshot() {
  local dir="${1%/}" path rel
  local -a lines=() mode=(stat -c %a)
  case "$(uname -s)" in
    Darwin | *BSD) mode=(stat -f %Lp) ;;
  esac
  [[ -d $dir ]] || return 1
  while IFS= read -r -d '' path; do
    rel="${path#"$dir"}"
    printf -v rel '%q' "${rel:-/}"
    if [[ -L $path ]]; then
      lines+=("$rel link $(readlink -- "$path")")
    elif [[ -d $path ]]; then
      lines+=("$rel dir $("${mode[@]}" -- "$path")")
    elif [[ -f $path ]]; then
      lines+=("$rel file $(wc -c <"$path" | tr -d ' ') $("${mode[@]}" -- "$path")")
    else
      lines+=("$rel other")
    fi
  done < <(find "$dir/" -print0)
  printf '%s\n' "${lines[@]}" | LC_ALL=C sort
}
