#!/usr/bin/env bats
# shellcheck disable=SC2034
# Tests for scripts/performance/memory-usage-tracker.sh.
#
# Most tests read a fixture tree through --proc-root and replace `sleep` with a stand-in
# first on PATH, which records each interval it was asked to wait and returns at once. A
# kernel thread's status file has no Vm lines (probed: /proc/2/status, kthreadd, holds none).

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/performance/memory-usage-tracker.sh"
  PROC="$TEST_TMPDIR/proc"
  export SLEEP_CALLS="$TEST_TMPDIR/sleep.calls"
  : > "$SLEEP_CALLS"
  # The stand-in sleep: log the interval, then run $SLEEP_HOOK if one is set.
  stand_in sleep "$(cat <<'STUB'
printf '%s\n' "$*" >> "$SLEEP_CALLS"
if [ -n "${SLEEP_HOOK:-}" ]; then sh "$SLEEP_HOOK"; fi
STUB
  )"
}

teardown() { utilifex_test_teardown; }

# status_text RSS_KB: a status file shaped as proc_pid_status(5) prints it.
status_text() {
  printf 'Name:\tworker\nVmPeak:\t   20000 kB\nVmSize:\t   18000 kB\nVmData:\t    9000 kB\nVmRSS:\t %7s kB\nThreads:\t3\n' "$1"
}

# fake_process PID RSS_KB
fake_process() {
  mkdir -p "$PROC/$1"
  status_text "$2" > "$PROC/$1/status"
}

# The script refuses to run anywhere but Linux, fixture tree or not.
with_stand_in_sleep() {
  linux_only
  PATH="$TEST_TMPDIR/bin:$PATH"
}

ndjson_lines() {
  wc -l < "$TEST_TMPDIR/mem.ndjson" | tr -d ' '
}

@test "memory-usage-tracker: --help mentions --pid/--duration/--interval" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--pid"* ]]
  [[ "$output" == *"--duration"* ]]
  [[ "$output" == *"--interval"* ]]
}

@test "memory-usage-tracker: missing --pid errors" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "memory-usage-tracker: --pid without a value is a usage error naming it" {
  run "$SCRIPT" --pid
  [ "$status" -eq 2 ]
  assert_contains "$output" "--pid requires a value"
}

@test "memory-usage-tracker: refuses non-numeric PID" {
  run "$SCRIPT" --pid abc
  [ "$status" -eq 2 ]
}

@test "memory-usage-tracker: nonexistent PID errors" {
  linux_only
  run "$SCRIPT" --pid 99999999 --duration 1 --interval 1
  [ "$status" -eq 2 ]
}

@test "memory-usage-tracker: a fractional --duration is a duration, not an arithmetic error" {
  linux_only
  run "$SCRIPT" --pid $$ --duration 0.5 --interval 1 --ndjson "$TEST_TMPDIR/mem.ndjson"
  [ "$status" -eq 0 ]
  [ "$(ndjson_lines)" -eq 1 ]
}

@test "memory-usage-tracker: an --interval of 0 is a usage error" {
  linux_only
  run "$SCRIPT" --pid $$ --duration 1 --interval 0
  [ "$status" -eq 2 ]
}

@test "memory-usage-tracker: an --interval that is not a number is a usage error" {
  linux_only
  run "$SCRIPT" --pid $$ --duration 1 --interval soon
  [ "$status" -eq 2 ]
}

@test "memory-usage-tracker: an --ndjson path that is a directory exits 2" {
  linux_only
  mkdir -p "$TEST_TMPDIR/out"
  run "$SCRIPT" --pid $$ --duration 0 --ndjson "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
}

@test "memory-usage-tracker: no sample is taken after --duration has passed" {
  fake_process 4242 1000
  with_stand_in_sleep
  # Samples at 0, 0.4 and 0.8 seconds; the next would fall at 1.2, past the duration.
  run "$SCRIPT" --proc-root "$PROC" --pid 4242 --duration 1 --interval 0.4 \
    --ndjson "$TEST_TMPDIR/mem.ndjson" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ "$(ndjson_lines)" -eq 3 ]
  assert_equal "$(cat "$SLEEP_CALLS")" "$(printf '0.4\n0.4')"
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"samples": 3,'* ]]
}

@test "memory-usage-tracker: a --duration of 0 takes one sample and never sleeps" {
  fake_process 4242 1000
  with_stand_in_sleep
  run "$SCRIPT" --proc-root "$PROC" --pid 4242 --duration 0 --interval 1 \
    --ndjson "$TEST_TMPDIR/mem.ndjson"
  [ "$status" -eq 0 ]
  [ "$(ndjson_lines)" -eq 1 ]
  [ ! -s "$SLEEP_CALLS" ]
}

@test "memory-usage-tracker: PID 1 is read like any other process" {
  fake_process 1 1000
  with_stand_in_sleep
  run "$SCRIPT" --proc-root "$PROC" --pid 1 --duration 0
  [ "$status" -eq 0 ]
}

@test "memory-usage-tracker: the summary reports RSS first, last, peak and growth" {
  fake_process 4242 1000
  status_text 1500 > "$TEST_TMPDIR/grown"
  printf 'cp "%s" "%s"\n' "$TEST_TMPDIR/grown" "$PROC/4242/status" > "$TEST_TMPDIR/grow.sh"
  with_stand_in_sleep
  SLEEP_HOOK="$TEST_TMPDIR/grow.sh" run "$SCRIPT" --proc-root "$PROC" --pid 4242 \
    --duration 1 --interval 1 --ndjson "$TEST_TMPDIR/mem.ndjson" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ $report == *'"rss_first_kb": 1000,'* ]]
  [[ $report == *'"rss_last_kb": 1500,'* ]]
  [[ $report == *'"rss_max_kb": 1500,'* ]]
  [[ $report == *'"rss_growth_kb": 500'* ]]
  run python3 -c 'import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
print(" ".join("%d:%d:%d" % (r["seq"], r["vm_rss_kb"], r["threads"]) for r in rows))' \
    "$TEST_TMPDIR/mem.ndjson"
  assert_equal "$output" "1:1000:3 2:1500:3"
}

@test "memory-usage-tracker: a process that ends during the run leaves a partial series, exit 2" {
  # docs/style.md: 2 is a run that "could do only part of its job". The script exists to
  # record a series over --duration, not to watch whether the process lives: a short series
  # is part of the job, kept on disk and in the report.
  fake_process 4242 1000
  printf 'rm -rf "%s"\n' "$PROC/4242" > "$TEST_TMPDIR/end.sh"
  with_stand_in_sleep
  SLEEP_HOOK="$TEST_TMPDIR/end.sh" run "$SCRIPT" --proc-root "$PROC" --pid 4242 \
    --duration 5 --interval 1 --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ $report == *'"samples": 1,'* ]]
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" "the series is partial"
  assert_contains "$report" "ended before sample 2"
}

@test "memory-usage-tracker: a kernel thread, with no VmRSS, is refused rather than read as 0" {
  mkdir -p "$PROC/2"
  printf 'Name:\tkthreadd\nThreads:\t1\n' > "$PROC/2/status"
  with_stand_in_sleep
  run "$SCRIPT" --proc-root "$PROC" --pid 2 --duration 0 --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" "no VmRSS"
}

@test "memory-usage-tracker: a status value that is not a number exits 2" {
  fake_process 4242 abc
  with_stand_in_sleep
  run "$SCRIPT" --proc-root "$PROC" --pid 4242 --duration 0
  [ "$status" -eq 2 ]
}

# Control: the old script printed the same dry-run plan.
@test "memory-usage-tracker: dry-run produces report without sleeping" {
  # A dry run of a Linux-only tool: elsewhere the script refuses before it, exit 2.
  linux_only
  run "$SCRIPT" --pid 12345 --duration 60 --interval 1 --dry-run \
    --json-report="$TEST_TMPDIR/r.json" --log-level INFO
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
}

# Control: the old script passed this too; it is the one run against the real /proc.
@test "memory-usage-tracker: a real run on this shell writes parseable NDJSON" {
  linux_only
  run "$SCRIPT" --pid $$ --duration 0 --interval 1 \
    --ndjson "$TEST_TMPDIR/mem.ndjson" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ "$(ndjson_lines)" -eq 1 ]
  python3 -c 'import json,sys
[json.loads(l) for l in open(sys.argv[1])]' "$TEST_TMPDIR/mem.ndjson"
}

@test "memory-usage-tracker: an --ndjson that is a symbolic link or a FIFO is refused, its target untouched" {
  # The series is written through lib/bash/files.sh, which refuses both; a plain redirection
  # truncated the link's target and wrote the samples there.
  fake_process 4242 1000
  with_stand_in_sleep
  printf 'keep\n' >"$TEST_TMPDIR/target"
  ln -s target "$TEST_TMPDIR/link.ndjson"
  mkfifo "$TEST_TMPDIR/fifo.ndjson"
  local dest
  for dest in link.ndjson fifo.ndjson; do
    run "$SCRIPT" --proc-root "$PROC" --pid 4242 --duration 0 --ndjson "$TEST_TMPDIR/$dest"
    [ "$status" -eq 2 ]
    assert_contains "$output" "$TEST_TMPDIR/$dest"
  done
  assert_equal "$(cat "$TEST_TMPDIR/target")" "keep"
  [ -L "$TEST_TMPDIR/link.ndjson" ]
  [ -p "$TEST_TMPDIR/fifo.ndjson" ]
}

@test "memory-usage-tracker: the samples taken before the process ended are saved to --ndjson" {
  fake_process 4242 1000
  printf 'rm -rf "%s"\n' "$PROC/4242" > "$TEST_TMPDIR/end.sh"
  with_stand_in_sleep
  SLEEP_HOOK="$TEST_TMPDIR/end.sh" run "$SCRIPT" --proc-root "$PROC" --pid 4242 \
    --duration 5 --interval 1 --ndjson "$TEST_TMPDIR/mem.ndjson"
  [ "$status" -eq 2 ]
  [ "$(ndjson_lines)" -eq 1 ]
}

@test "memory-usage-tracker: a run that fails after a sample still saves the samples it took" {
  fake_process 4242 1000
  status_text abc > "$TEST_TMPDIR/broken"
  printf 'cp "%s" "%s"\n' "$TEST_TMPDIR/broken" "$PROC/4242/status" > "$TEST_TMPDIR/break.sh"
  with_stand_in_sleep
  SLEEP_HOOK="$TEST_TMPDIR/break.sh" run "$SCRIPT" --proc-root "$PROC" --pid 4242 \
    --duration 3 --interval 1 --ndjson "$TEST_TMPDIR/mem.ndjson"
  [ "$status" -eq 2 ]
  [ "$(ndjson_lines)" -eq 1 ]
  run ls -A "$TEST_TMPDIR"
  [[ $output != *"mem.ndjson."* ]]
}

@test "memory-usage-tracker: a first sample that fails leaves an existing --ndjson as it was" {
  # A series with no sample is not a partial series: the empty file the samples would have been
  # appended to was renamed over a complete series from an earlier run.
  fake_process 4242 abc
  printf '{"seq":1}\n' >"$TEST_TMPDIR/mem.ndjson"
  with_stand_in_sleep
  run "$SCRIPT" --proc-root "$PROC" --pid 4242 --duration 0 --ndjson "$TEST_TMPDIR/mem.ndjson"
  [ "$status" -eq 2 ]
  assert_equal "$(cat "$TEST_TMPDIR/mem.ndjson")" '{"seq":1}'
  run ls -A "$TEST_TMPDIR"
  [[ $output != *"mem.ndjson."* ]]
}

@test "memory-usage-tracker: --dry-run writes no series and creates no directory" {
  linux_only
  fake_process 4242 1000
  mkdir work
  local before
  before="$(tree_snapshot "$TEST_TMPDIR/work")"
  run "$SCRIPT" --proc-root "$PROC" --pid 4242 --duration 1 --dry-run \
    --ndjson "$TEST_TMPDIR/work/sub/mem.ndjson"
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/work")" "$before"
}

# The time of each sample is read with now_epoch (lib/bash/portable.sh), which holds date(1)'s
# output to a whole number: a date that exits 0 printing nothing once wrote `"ts_unix":,`, a line
# that is not JSON, and the run exited 0.

@test "memory-usage-tracker: a clock that prints nothing at a sample ends the run with 2, no bad line" {
  fake_process 4242 1000
  with_stand_in_sleep
  # date answers the report's start, then prints nothing when a sample asks for the time.
  stand_in date "if [[ \$* == +%s && -e $(printf %q "$TEST_TMPDIR/started") ]]; then exit 0; fi
[[ \$* != +%s ]] || : >$(printf %q "$TEST_TMPDIR/started")
exec $(printf %q "$(command -v date)") \"\$@\""
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --proc-root "$PROC" --pid 4242 --duration 0 \
    --ndjson "$TEST_TMPDIR/mem.ndjson" --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *'date +%s printed "", not a number of seconds'* ]]
  if [[ -e $TEST_TMPDIR/mem.ndjson ]]; then
    [[ "$(cat "$TEST_TMPDIR/mem.ndjson")" != *'"ts_unix":,'* ]]
    jq -e . "$TEST_TMPDIR/mem.ndjson" >/dev/null || [ ! -s "$TEST_TMPDIR/mem.ndjson" ]
  fi
  [ "$(jq -r .status "$TEST_TMPDIR/r.json")" = failure ]
}

@test "memory-usage-tracker: a clock that prints nothing from the start ends the run with 2" {
  fake_process 4242 1000
  with_stand_in_sleep
  stand_in date 'exit 0'
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --proc-root "$PROC" --pid 4242 --duration 0 \
    --ndjson "$TEST_TMPDIR/mem.ndjson"
  [ "$status" -eq 2 ]
  [ ! -s "$TEST_TMPDIR/mem.ndjson" ]
}
