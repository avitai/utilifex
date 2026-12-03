#!/usr/bin/env bats
# shellcheck disable=SC2034
# Tests for scripts/performance/flamegraph-from-perf.sh, with stand-ins for perf and the
# renderers first on PATH.
#
# What the stand-ins imitate:
# - perf record as an unprivileged user with kernel.perf_event_paranoid at 4 (probed, perf
#   6.8.12): prints "Access to performance monitoring and observability operations is
#   limited.", leaves an empty output file and exits 255.
# - perf record with a command (tools/perf/builtin-record.c, v6.8, __cmd_record): "else if
#   (WIFEXITED(exit_status)) status = WEXITSTATUS(exit_status);" so perf exits with the
#   profiled command's own status.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/performance/flamegraph-from-perf.sh"
  STUB_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"
  export PERF_CALLS="$TEST_TMPDIR/perf.calls"
}

teardown() { utilifex_test_teardown; }

# perf: `record` writes PERF_DATA_BYTES (default "samples") to its -o file and exits
# PERF_RECORD_RC; `script` prints stacks and exits PERF_SCRIPT_RC. Every argv is logged.
stub_perf() {
  stand_in perf "$(cat <<'STUB'
printf '%s\n' "$*" >> "$PERF_CALLS"
case "$1" in
  record)
    out=""
    while [[ $# -gt 0 ]]; do
      [[ $1 == -o ]] && out="$2"
      shift
    done
    printf '%s' "${PERF_DATA_BYTES-samples}" > "$out"
    exit "${PERF_RECORD_RC:-0}"
    ;;
  script)
    printf 'main;work 1\n'
    exit "${PERF_SCRIPT_RC:-0}"
    ;;
esac
STUB
  )"
}

# inferno renderers: collapse copies stdin; flamegraph prints a small SVG, or fails.
stub_inferno() {
  stand_in inferno-collapse-perf "$(printf 'cat\n')"
  stand_in inferno-flamegraph "$(cat <<'STUB'
cat > /dev/null
[ "${RENDER_RC:-0}" -eq 0 ] || exit "$RENDER_RC"
printf '<svg>flame</svg>\n'
STUB
  )"
}

# PATH holding the stand-ins and the system tools, but no renderer from the host. The
# directories come from system_dirs, which keeps the bash running the tests first: on macOS
# /bin/bash is 3.2, which the library refuses.
use_stubs() {
  PATH="$STUB_BIN:$(system_dirs)"
}

@test "flamegraph-from-perf: --help mentions both modes" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--pid"* ]]
  [[ "$output" == *"COMMAND"* ]]
}

@test "flamegraph-from-perf: missing target errors" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "flamegraph-from-perf: invalid --pid errors" {
  run "$SCRIPT" --pid abc
  [ "$status" -eq 2 ]
}

@test "flamegraph-from-perf: --pid without a value is a usage error naming it" {
  run "$SCRIPT" --pid
  [ "$status" -eq 2 ]
  assert_contains "$output" "--pid requires a value"
}

@test "flamegraph-from-perf: a --duration that is not a number is a usage error" {
  run "$SCRIPT" --pid 1234 --duration soon --dry-run
  [ "$status" -eq 2 ]
}

@test "flamegraph-from-perf: a --freq that is not a whole number is a usage error" {
  run "$SCRIPT" --pid 1234 --freq 9.9 --dry-run
  [ "$status" -eq 2 ]
}

@test "flamegraph-from-perf: cannot specify both --pid and --" {
  run "$SCRIPT" --pid 1234 -- ls /
  [ "$status" -eq 2 ]
}

# Control: the old script printed the same invocation.
@test "flamegraph-from-perf: dry-run with --pid lists perf invocation" {
  run "$SCRIPT" --pid 1234 --duration 5 --output "$TEST_TMPDIR/p.svg" \
    --dry-run --json-report="$TEST_TMPDIR/r.json" --log-level INFO
  [ "$status" -eq 0 ]
  assert_contains "$output" "perf record -F 99 -g -o"
  assert_contains "$output" "--pid 1234 -- sleep 5"
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
}

# Control: the old script passed this too. It guards the success path of the rewrite,
# including the mode of the SVG, which is now written through a temporary file.
@test "flamegraph-from-perf: a successful run renders the SVG and reports its size" {
  stub_perf
  stub_inferno
  use_stubs
  umask 022
  run "$SCRIPT" --output "$TEST_TMPDIR/p.svg" --json-report="$TEST_TMPDIR/r.json" -- ls /
  [ "$status" -eq 0 ]
  assert_equal "$(cat "$TEST_TMPDIR/p.svg")" "<svg>flame</svg>"
  source_lib portable.sh
  assert_equal "$(file_mode "$TEST_TMPDIR/p.svg")" "644"
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"flamegraph_bytes": 17'* ]]
  assert_contains "$(cat "$PERF_CALLS")" "-- ls /"
}

@test "flamegraph-from-perf: perf refused by perf_event_paranoid exits 2, not perf's 255" {
  stub_perf
  stub_inferno
  use_stubs
  PERF_DATA_BYTES="" PERF_RECORD_RC=255 run "$SCRIPT" --pid 1234 --duration 1 \
    --output "$TEST_TMPDIR/p.svg" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ $report == *'"exit_code": 2'* ]]
  [[ $report == *'"status": "failure"'* ]]
  assert_contains "$report" "perf_event_paranoid"
  [ ! -e "$TEST_TMPDIR/p.svg" ]
}

@test "flamegraph-from-perf: perf exiting 0 with no samples is a failure with exit 2" {
  stub_perf
  stub_inferno
  use_stubs
  PERF_DATA_BYTES="" run "$SCRIPT" --pid 1234 --duration 1 \
    --output "$TEST_TMPDIR/p.svg" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"exit_code": 2'* ]]
}

@test "flamegraph-from-perf: with --pid, perf failing after writing samples exits 2" {
  stub_perf
  stub_inferno
  use_stubs
  PERF_RECORD_RC=1 run "$SCRIPT" --pid 1234 --duration 1 --output "$TEST_TMPDIR/p.svg"
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_TMPDIR/p.svg" ]
}

@test "flamegraph-from-perf: a profiled command's own failure still renders, with a warning" {
  stub_perf
  stub_inferno
  use_stubs
  PERF_RECORD_RC=3 run "$SCRIPT" --output "$TEST_TMPDIR/p.svg" \
    --json-report="$TEST_TMPDIR/r.json" -- false
  [ "$status" -eq 0 ]
  [ -s "$TEST_TMPDIR/p.svg" ]
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" "exited 3"
}

@test "flamegraph-from-perf: a failing perf script exits 2" {
  stub_perf
  stub_inferno
  use_stubs
  PERF_SCRIPT_RC=1 run "$SCRIPT" --output "$TEST_TMPDIR/p.svg" -- ls /
  [ "$status" -eq 2 ]
}

@test "flamegraph-from-perf: a failing renderer exits 2 and leaves the old SVG in place" {
  stub_perf
  stub_inferno
  use_stubs
  printf 'old\n' > "$TEST_TMPDIR/p.svg"
  RENDER_RC=1 run "$SCRIPT" --output "$TEST_TMPDIR/p.svg" -- ls /
  [ "$status" -eq 2 ]
  assert_equal "$(cat "$TEST_TMPDIR/p.svg")" "old"
}

@test "flamegraph-from-perf: no renderer is refused before perf runs" {
  stub_perf
  use_stubs
  run "$SCRIPT" --output "$TEST_TMPDIR/p.svg" -- ls /
  [ "$status" -eq 2 ]
  [ ! -e "$PERF_CALLS" ]
}

@test "flamegraph-from-perf: an output directory that does not exist is refused before perf runs" {
  stub_perf
  stub_inferno
  use_stubs
  run "$SCRIPT" --output "$TEST_TMPDIR/nodir/p.svg" -- ls /
  [ "$status" -eq 2 ]
  [ ! -e "$PERF_CALLS" ]
}

# Control: the old script removed its data file too (from its log directory).
@test "flamegraph-from-perf: the perf data is removed after the run" {
  stub_perf
  stub_inferno
  use_stubs
  export TMPDIR="$TEST_TMPDIR/tmp"
  mkdir -p "$TMPDIR"
  run "$SCRIPT" --output "$TEST_TMPDIR/p.svg" -- ls /
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "flamegraph: an --output of -- is a file name, and the command after -- keeps its flags" {
  # The script split its arguments at the first `--` itself, the value of --output included.
  run "$SCRIPT" --output -- --freq 99 -- sort -n -h
  [[ "$output" != *"Usage:"* ]]
  [[ "$output" != *"unknown argument"* ]]
  [[ "$output" != *"requires a value"* ]]
}

@test "flamegraph-from-perf: --dry-run creates no output and no perf data" {
  mkdir work
  local before
  before="$(tree_snapshot "$TEST_TMPDIR/work")"
  cd work
  run "$SCRIPT" --pid 1234 --duration 5 --output "$TEST_TMPDIR/work/p.svg" --dry-run
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/work")" "$before"
}
