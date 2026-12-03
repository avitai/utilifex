#!/usr/bin/env bats
# shellcheck disable=SC2034
# Tests for scripts/performance/hyperfine-runner.sh, with a stand-in hyperfine first on PATH.
#
# The stand-in writes what hyperfine v1.19.0 documents. hyperfine(1): "--export-json FILE
# Export the timing summary statistics and timings of individual runs as JSON to the given
# FILE. The output time unit is always seconds." Each entry of "results" holds the fields of
# BenchmarkResult (src/benchmark/benchmark_result.rs): command, mean, stddev, median, user,
# system, min, max, times, exit_codes. "--export-markdown FILE" writes a Markdown table.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/performance/hyperfine-runner.sh"
  export HF_CALLS="$TEST_TMPDIR/hyperfine.calls"
  stand_in hyperfine "$(cat <<'STUB'
# One argument per line, then a blank line.
printf '%s\n' "$@" "" >> "$HF_CALLS"
json="" markdown="" commands=() seen_sep=0
while [[ $# -gt 0 ]]; do
  if ((seen_sep)); then commands+=("$1"); shift; continue; fi
  case "$1" in
    --export-json) json="$2"; shift 2 ;;
    --export-json=*) json="${1#*=}"; shift ;;
    --export-markdown) markdown="$2"; shift 2 ;;
    --export-markdown=*) markdown="${1#*=}"; shift ;;
    --warmup | --min-runs | --max-runs | --prepare) shift 2 ;;
    --) seen_sep=1; shift ;;
    -*) shift ;;
    *) commands+=("$1"); shift ;;
  esac
done
if [[ ${HF_RC:-0} -ne 0 ]]; then
  echo "Error: Command terminated with non-zero exit code: 1." >&2
  exit "$HF_RC"
fi
# HF_FAIL_SECOND: as hyperfine does, write the exports after the first benchmark, then stop
# when the second command fails (src/benchmark/scheduler.rs writes the exports after each
# benchmark, so a run that stops leaves the results so far).
if [[ -n ${HF_FAIL_SECOND:-} ]]; then
  [[ -z $json ]] || printf '{"results": [{"command": "%s", "mean": 0.01, "exit_codes": [0]}]}\n' \
    "${commands[0]}" > "$json"
  [[ -z $markdown ]] || printf '| Command | Mean [ms] |\n|:---|---:|\n' > "$markdown"
  echo "Error: Command terminated with non-zero exit code: 1." >&2
  exit 1
fi
if [[ -n $json && -z ${HF_SKIP_JSON:-} ]]; then
  {
    printf '{"results": ['
    sep=""
    for c in "${commands[@]}"; do
      printf '%s{"command": "%s", "mean": 0.01, "stddev": 0.001, "median": 0.01, "user": 0.005, "system": 0.001, "min": 0.009, "max": 0.011, "times": [0.009, 0.011], "exit_codes": [0, 0]}' "$sep" "$c"
      sep=", "
    done
    printf ']}\n'
  } > "$json"
fi
[[ -z $markdown ]] || printf '| Command | Mean [ms] |\n|:---|---:|\n' > "$markdown"
STUB
  )"
}

teardown() { utilifex_test_teardown; }

with_stand_in() {
  PATH="$TEST_TMPDIR/bin:$PATH"
}

@test "hyperfine-runner: --help mentions key flags" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--command"* ]]
  [[ "$output" == *"--warmup"* ]]
  [[ "$output" == *"--shell-none"* ]]
}

@test "hyperfine-runner: missing --command errors" {
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "hyperfine-runner: --command without a value is a usage error naming it" {
  run "$SCRIPT" --command
  [ "$status" -eq 2 ]
  assert_contains "$output" "--command requires a value"
}

@test "hyperfine-runner: an empty --command is a usage error" {
  with_stand_in
  run "$SCRIPT" --command ''
  [ "$status" -eq 2 ]
  [ ! -e "$HF_CALLS" ]
}

@test "hyperfine-runner: a --warmup that is not a whole number is refused before hyperfine runs" {
  with_stand_in
  run "$SCRIPT" --command 'true' --warmup soon
  [ "$status" -eq 2 ]
  [ ! -e "$HF_CALLS" ]
}

# Against the old script this ran the command: bash evaluates an array subscript, and the
# command substitution in it, when a variable name is compared in (( )).
@test "hyperfine-runner: a --max-runs that is not a whole number is refused before arithmetic" {
  with_stand_in
  run "$SCRIPT" --command 'true' --max-runs "DRY_RUN[\$(touch $TEST_TMPDIR/ran)]"
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_TMPDIR/ran" ]
}

@test "hyperfine-runner: a --max-runs below --min-runs is refused" {
  with_stand_in
  run "$SCRIPT" --command 'true' --min-runs 10 --max-runs 5
  [ "$status" -eq 2 ]
  [ ! -e "$HF_CALLS" ]
}

# Control: the old script passed this too; it guards the success path of the rewrite.
@test "hyperfine-runner: a run writes hyperfine's JSON and a success report" {
  with_stand_in
  run "$SCRIPT" --command 'sleep 0.01' --warmup 0 --min-runs 2 \
    --hyperfine-json "$TEST_TMPDIR/hf/out.json" --markdown-out "$TEST_TMPDIR/out.md" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  python3 -c 'import json, sys
data = json.load(open(sys.argv[1]))
assert [r["command"] for r in data["results"]] == ["sleep 0.01"]' "$TEST_TMPDIR/hf/out.json"
  [ -s "$TEST_TMPDIR/out.md" ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ $report == *'"commands": 1'* ]]
  [[ $report == *'"status": "success"'* ]]
}

@test "hyperfine-runner: a command that starts with a dash reaches hyperfine as a command" {
  with_stand_in
  run "$SCRIPT" --command '-v' --command 'true'
  [ "$status" -eq 0 ]
  # The commands follow a -- separator, so hyperfine cannot read '-v' as its own option.
  assert_contains "$(cat "$HF_CALLS")" "$(printf -- '--\n-v\ntrue')"
}

@test "hyperfine-runner: hyperfine failing exits 2, not hyperfine's own status" {
  with_stand_in
  HF_RC=1 run "$SCRIPT" --command 'false' --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  report="$(cat "$TEST_TMPDIR/r.json")"
  [[ $report == *'"exit_code": 2'* ]]
  assert_contains "$report" "hyperfine exited 1"
}

@test "hyperfine-runner: a JSON export hyperfine did not write is a failure" {
  with_stand_in
  HF_SKIP_JSON=1 run "$SCRIPT" --command 'true' --hyperfine-json "$TEST_TMPDIR/hf.json"
  [ "$status" -eq 2 ]
}

@test "hyperfine-runner: missing hyperfine exits 2" {
  # PATH holds the tools the script runs, without hyperfine.
  system_path
  PATH="$TEST_TMPDIR/sys" run "$SCRIPT" --command 'true' --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" "hyperfine"
}

@test "hyperfine-runner: dry-run shows the argv with each command quoted" {
  run "$SCRIPT" --command 'sleep 0.05' --dry-run --log-level INFO \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  assert_contains "$output" "DRY-RUN: would run: hyperfine --warmup 3 --min-runs 10 -- sleep\\ 0.05"
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
}

# Control: the old script created no directories in a dry run either.
@test "hyperfine-runner: a dry run creates no output directories" {
  run "$SCRIPT" --command 'true' --dry-run \
    --hyperfine-json "$TEST_TMPDIR/hf/out.json" --markdown-out "$TEST_TMPDIR/md/out.md"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/hf" ]
  [ ! -e "$TEST_TMPDIR/md" ]
}

@test "hyperfine-runner: --dry-run changes nothing in the working directory" {
  mkdir work
  local before
  before="$(tree_snapshot "$TEST_TMPDIR/work")"
  cd work
  run "$SCRIPT" --command 'true' --dry-run --hyperfine-json "$TEST_TMPDIR/work/out.json" \
    --markdown-out "$TEST_TMPDIR/work/out.md"
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/work")" "$before"
}

@test "hyperfine-runner: an export it could not write is refused before anything is benchmarked" {
  with_stand_in
  mkdir -p "$TEST_TMPDIR/out.json"
  run "$SCRIPT" --command 'true' --hyperfine-json "$TEST_TMPDIR/out.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"$TEST_TMPDIR/out.json"* ]]
  [ ! -e "$HF_CALLS" ]
}

@test "hyperfine-runner: a run that fails after the first benchmark keeps the previous exports" {
  # hyperfine writes its exports after each benchmark: the partial export of a run that then
  # failed replaced the complete one of the run before, while the script exited 2.
  with_stand_in
  mkdir out
  printf 'previous complete export\n' > out/hf.json
  printf 'previous summary\n' > out/hf.md
  local before
  before="$(tree_snapshot "$TEST_TMPDIR/out")"
  HF_FAIL_SECOND=1 run "$SCRIPT" --command 'true' --command 'false' \
    --hyperfine-json "$TEST_TMPDIR/out/hf.json" --markdown-out "$TEST_TMPDIR/out/hf.md"
  [ "$status" -eq 2 ]
  [ "$(cat out/hf.json)" = "previous complete export" ]
  [ "$(cat out/hf.md)" = "previous summary" ]
  # No temporary export is left beside them.
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/out")" "$before"
}

@test "hyperfine-runner: hyperfine is given a temporary export and the export appears only on success" {
  with_stand_in
  run "$SCRIPT" --command 'true' --hyperfine-json "$TEST_TMPDIR/hf.json"
  [ "$status" -eq 0 ]
  [ -s "$TEST_TMPDIR/hf.json" ]
  [[ "$(cat "$HF_CALLS")" == *"--export-json=$TEST_TMPDIR/hf.json."??????$'\n'* ]]
}
