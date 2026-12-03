#!/usr/bin/env bats
# shellcheck disable=SC2034
# Tests for scripts/system/cgroup-snapshot.sh.
#
# The tests read fixture trees through --cgroup-root and replace `sleep` with a stand-in
# first on PATH, which records each interval and returns at once. What the fixtures follow,
# from the kernel's Documentation/admin-guide/cgroup-v2.rst:
# - cpu.stat: "This file exists whether the controller is enabled or not."
# - memory.current: "A read-only single value file which exists on non-root cgroups."
# - a controller's files appear only where it is enabled: "enabling it creates the
#   controller's interface files in the child cgroups."
# - cpu.pressure, memory.pressure, io.pressure: "Shows pressure stall information"; the
#   root cgroup on this host (6.8) holds them, as kernels built without PSI do not.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/system/cgroup-snapshot.sh"
  ROOT="$TEST_TMPDIR/cg"
  mkdir -p "$ROOT" "$TEST_TMPDIR/bin"
  : > "$ROOT/cgroup.controllers"
  export SLEEP_CALLS="$TEST_TMPDIR/sleep.calls"
  : > "$SLEEP_CALLS"
  stand_in sleep "$(cat <<'STUB'
printf '%s\n' "$*" >> "$SLEEP_CALLS"
if [ -n "${SLEEP_HOOK:-}" ]; then sh "$SLEEP_HOOK"; fi
STUB
  )"
}

teardown() { utilifex_test_teardown; }

# fake_cgroup NAME MEMORY_BYTES: a cgroup with cpu.stat, memory.current and PSI files.
fake_cgroup() {
  local dir="$ROOT/$1" kind
  mkdir -p "$dir"
  printf 'usage_usec 10\nuser_usec 6\nsystem_usec 4\n' > "$dir/cpu.stat"
  printf '%s\n' "$2" > "$dir/memory.current"
  for kind in cpu memory io; do
    printf 'some avg10=0.42 avg60=0.31 avg300=0.10 total=12345\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' \
      > "$dir/$kind.pressure"
  done
}

# The script refuses to run anywhere but Linux, fixture tree or not.
with_stand_in_sleep() {
  linux_only
  PATH="$TEST_TMPDIR/bin:$PATH"
}

ndjson_lines() {
  wc -l < "$TEST_TMPDIR/cg.ndjson" | tr -d ' '
}

# first_sample KEY: one field of the first NDJSON line, as JSON.
first_sample() {
  python3 -c 'import json, sys
print(json.dumps(json.loads(open(sys.argv[1]).readline())[sys.argv[2]]))' "$TEST_TMPDIR/cg.ndjson" "$1"
}

@test "cgroup-snapshot: --help mentions key flags" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--cgroup"* ]]
  [[ "$output" == *"--duration"* ]]
  [[ "$output" == *"--cgroup-root"* ]]
}

@test "cgroup-snapshot: missing --cgroup errors" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "cgroup-snapshot: --cgroup-root without a value is a usage error naming it" {
  run "$SCRIPT" --cgroup user.slice --cgroup-root
  [ "$status" -eq 2 ]
  assert_contains "$output" "--cgroup-root requires a value"
}

# Control: the old script refused a tree without cgroup.controllers too.
@test "cgroup-snapshot: missing cgroup.controllers (v1) is rejected" {
  linux_only
  mkdir -p "$TEST_TMPDIR/fakecg"
  run "$SCRIPT" --cgroup user.slice --cgroup-root "$TEST_TMPDIR/fakecg" \
    --duration 1 --interval 1 --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"v2 not detected"* ]]
}

# Control: the old script refused a missing cgroup too.
@test "cgroup-snapshot: nonexistent cgroup path errors" {
  linux_only
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup does/not/exist --duration 0
  [ "$status" -eq 2 ]
}

@test "cgroup-snapshot: a --cgroup that climbs out of the root is refused" {
  linux_only
  fake_cgroup inside 4096
  mkdir -p "$TEST_TMPDIR/outside"
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup ../outside --duration 0
  [ "$status" -eq 2 ]
}

@test "cgroup-snapshot: a fractional --duration is a duration, not an arithmetic error" {
  fake_cgroup app.slice 4096
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 0.5 --interval 1 \
    --ndjson "$TEST_TMPDIR/cg.ndjson"
  [ "$status" -eq 0 ]
  [ "$(ndjson_lines)" -eq 1 ]
}

@test "cgroup-snapshot: an --interval of 0 is a usage error" {
  fake_cgroup app.slice 4096
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 1 --interval 0
  [ "$status" -eq 2 ]
}

@test "cgroup-snapshot: no sample is taken after --duration has passed" {
  fake_cgroup app.slice 4096
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 1 --interval 0.4 \
    --ndjson "$TEST_TMPDIR/cg.ndjson" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ "$(ndjson_lines)" -eq 3 ]
  assert_equal "$(cat "$SLEEP_CALLS")" "$(printf '0.4\n0.4')"
}

# Control: the old script passed this too.
@test "cgroup-snapshot: a run always takes at least one sample" {
  fake_cgroup app.slice 4096
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 0 --interval 1 \
    --ndjson "$TEST_TMPDIR/cg.ndjson"
  [ "$status" -eq 0 ]
  [ "$(ndjson_lines)" -eq 1 ]
  [ ! -s "$SLEEP_CALLS" ]
}

# Control: the old script passed this too.
@test "cgroup-snapshot: the summary reports memory first, last, peak and the CPU used" {
  fake_cgroup app.slice 4096
  printf 'printf "8192\\n" > "%s"; printf "usage_usec 70\\nuser_usec 40\\nsystem_usec 30\\n" > "%s"\n' \
    "$ROOT/app.slice/memory.current" "$ROOT/app.slice/cpu.stat" > "$TEST_TMPDIR/grow.sh"
  with_stand_in_sleep
  SLEEP_HOOK="$TEST_TMPDIR/grow.sh" run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice \
    --duration 1 --interval 1 --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ $report == *'"mem_first_bytes": 4096,'* ]]
  [[ $report == *'"mem_last_bytes": 8192,'* ]]
  [[ $report == *'"mem_max_bytes": 8192,'* ]]
  [[ $report == *'"mem_growth_bytes": 4096,'* ]]
  [[ $report == *'"cpu_delta_usec": 60'* ]]
}

@test "cgroup-snapshot: the root cgroup has no memory.current, so its memory is null, not 0" {
  fake_cgroup . 4096
  rm "$ROOT/memory.current"
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup / --duration 0 \
    --ndjson "$TEST_TMPDIR/cg.ndjson" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  assert_equal "$(first_sample mem_current_bytes)" "null"
  assert_equal "$(first_sample cpu_psi_avg10)" "0.42"
  report="$(cat "$TEST_TMPDIR/r.json")"
  assert_contains "$report" "memory.current is not present"
  [[ $report != *'"mem_first_bytes"'* ]]
}

@test "cgroup-snapshot: absent pressure files give null, not 0.00" {
  fake_cgroup app.slice 4096
  rm "$ROOT/app.slice/"*.pressure
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 0 \
    --ndjson "$TEST_TMPDIR/cg.ndjson"
  [ "$status" -eq 0 ]
  assert_equal "$(first_sample io_psi_avg10)" "null"
}

@test "cgroup-snapshot: a memory.current that cannot be read exits 2, not 0 bytes" {
  fake_cgroup app.slice 4096
  # A directory in its place cannot be read by any user, root included.
  rm "$ROOT/app.slice/memory.current"
  mkdir "$ROOT/app.slice/memory.current"
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 0
  [ "$status" -eq 2 ]
}

@test "cgroup-snapshot: a memory.current that is not a number exits 2" {
  fake_cgroup app.slice max
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 0
  [ "$status" -eq 2 ]
}

@test "cgroup-snapshot: a missing cpu.stat exits 2" {
  fake_cgroup app.slice 4096
  rm "$ROOT/app.slice/cpu.stat"
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 0
  [ "$status" -eq 2 ]
}

@test "cgroup-snapshot: a pressure file without a some line exits 2" {
  fake_cgroup app.slice 4096
  printf 'nonsense\n' > "$ROOT/app.slice/cpu.pressure"
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 0
  [ "$status" -eq 2 ]
}

@test "cgroup-snapshot: a first sample that fails leaves an existing --ndjson as it was" {
  # A series with no sample is not a partial series: the empty file the samples would have been
  # appended to was renamed over a complete series from an earlier run.
  fake_cgroup app.slice 4096
  printf 'nonsense\n' > "$ROOT/app.slice/cpu.pressure"
  printf '{"seq":1}\n' > "$TEST_TMPDIR/cg.ndjson"
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 0 --ndjson "$TEST_TMPDIR/cg.ndjson"
  [ "$status" -eq 2 ]
  assert_equal "$(cat "$TEST_TMPDIR/cg.ndjson")" '{"seq":1}'
  run ls -A "$TEST_TMPDIR"
  [[ $output != *"cg.ndjson."* ]]
}

@test "cgroup-snapshot: a cgroup that disappears during the run leaves a partial series, exit 2" {
  # docs/style.md: 2 is a run that "could do only part of its job". The script exists to
  # record a series over --duration, not to watch whether the cgroup lives.
  fake_cgroup app.slice 4096
  printf 'rm -rf "%s"\n' "$ROOT/app.slice" > "$TEST_TMPDIR/gone.sh"
  with_stand_in_sleep
  SLEEP_HOOK="$TEST_TMPDIR/gone.sh" run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice \
    --duration 3 --interval 1 --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" "removed before sample 2"
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" "the series is partial"
}

# Control: the old script printed the same dry-run plan.
@test "cgroup-snapshot: dry-run writes a dry-run report" {
  fake_cgroup app.slice 4096
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 1 --interval 1 --dry-run \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
  [ ! -s "$SLEEP_CALLS" ]
}

# Control: the old script wrote this name as valid JSON too.
@test "cgroup-snapshot: a cgroup name with a backslash is written as valid JSON" {
  # systemd escapes '-' inside unit names as '\x2d', so names like this exist on real hosts.
  local name='system-systemd\x2dfsck.slice'
  fake_cgroup "$name" 4096
  with_stand_in_sleep
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup "$name" --duration 0 \
    --ndjson "$TEST_TMPDIR/cg.ndjson"
  [ "$status" -eq 0 ]
  run python3 -c 'import json, sys
print(json.loads(open(sys.argv[1]).readline())["cgroup"])' "$TEST_TMPDIR/cg.ndjson"
  [ "$status" -eq 0 ]
  assert_equal "$output" "$name"
}

@test "cgroup-snapshot: an --ndjson that is a symbolic link or a FIFO is refused, its target untouched" {
  # The series is written through lib/bash/files.sh, which refuses both; a plain redirection
  # truncated the link's target and wrote the samples there.
  fake_cgroup app.slice 4096
  with_stand_in_sleep
  printf 'keep\n' >"$TEST_TMPDIR/target"
  ln -s target "$TEST_TMPDIR/link.ndjson"
  mkfifo "$TEST_TMPDIR/fifo.ndjson"
  local dest
  for dest in link.ndjson fifo.ndjson; do
    run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 0 \
      --ndjson "$TEST_TMPDIR/$dest"
    [ "$status" -eq 2 ]
    assert_contains "$output" "$TEST_TMPDIR/$dest"
  done
  assert_equal "$(cat "$TEST_TMPDIR/target")" "keep"
  [ -L "$TEST_TMPDIR/link.ndjson" ]
  [ -p "$TEST_TMPDIR/fifo.ndjson" ]
}

@test "cgroup-snapshot: the samples taken before the cgroup went away are saved to --ndjson" {
  fake_cgroup app.slice 4096
  printf 'rm -rf "%s"\n' "$ROOT/app.slice" > "$TEST_TMPDIR/gone.sh"
  with_stand_in_sleep
  SLEEP_HOOK="$TEST_TMPDIR/gone.sh" run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice \
    --duration 3 --interval 1 --ndjson "$TEST_TMPDIR/cg.ndjson"
  [ "$status" -eq 2 ]
  [ "$(ndjson_lines)" -eq 1 ]
}

@test "cgroup-snapshot: --dry-run writes no series and creates no directory" {
  fake_cgroup app.slice 4096
  with_stand_in_sleep
  mkdir work
  local before
  before="$(tree_snapshot "$TEST_TMPDIR/work")"
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 1 --interval 1 --dry-run \
    --ndjson "$TEST_TMPDIR/work/sub/cg.ndjson"
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/work")" "$before"
}

# The time of each sample is read with now_epoch (lib/bash/portable.sh), which holds date(1)'s
# output to a whole number: a date that exits 0 printing nothing once put an empty "ts_unix" into
# a line that is not JSON, and the run exited 0.

@test "cgroup-snapshot: a clock that prints nothing at a sample ends the run with 2, no bad line" {
  fake_cgroup app.slice 4096
  with_stand_in_sleep
  # date answers the report's start, then prints nothing when a sample asks for the time.
  stand_in date "if [[ \$* == +%s && -e $(printf %q "$TEST_TMPDIR/started") ]]; then exit 0; fi
[[ \$* != +%s ]] || : >$(printf %q "$TEST_TMPDIR/started")
exec $(printf %q "$(command -v date)") \"\$@\""
  run "$SCRIPT" --cgroup-root "$ROOT" --cgroup app.slice --duration 0 --interval 1 \
    --ndjson "$TEST_TMPDIR/cg.ndjson" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *'date +%s printed "", not a number of seconds'* ]]
  [ ! -s "$TEST_TMPDIR/cg.ndjson" ] || jq -e . "$TEST_TMPDIR/cg.ndjson" >/dev/null
  [ "$(jq -r .status "$TEST_TMPDIR/r.json")" = failure ]
}
