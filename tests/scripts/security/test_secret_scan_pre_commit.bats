#!/usr/bin/env bats
# shellcheck disable=SC2034

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  UTILIFEX_LOG_LEVEL=INFO
  export UTILIFEX_LOG_LEVEL
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/security/secret-scan-pre-commit.sh"
  mkdir -p "$TEST_TMPDIR/src"
}

teardown() { utilifex_test_teardown; }

# A stand-in gitleaks that keeps the contract its documentation states, chosen by FAKE_SCAN.
# gitleaks README, "Exit Codes": "0 - no leaks present", "1 - leaks or error encountered",
# "126 - unknown flag"; --exit-code is the "exit code when leaks have been encountered
# (default 1)"; cmd/root.go writes the report whether or not there are findings, and
# exits 1 on an error before it looks at the findings.
#   clean          report [], exit 0
#   findings       two findings, exit with --exit-code (1 when not given)
#   crash          one finding written, then an error: exit 1
#   broken         an error before any report: exit 1
#   garbled        a report that is not JSON, exit with --exit-code
fake_gitleaks() {
  stand_in gitleaks 'report="" leaks=1
[[ $1 == dir ]] || { echo "unknown command \"$1\"" >&2; exit 126; }
shift
while [[ $# -gt 0 ]]; do
  case "$1" in
    --report-path) report="$2"; shift ;;
    --exit-code) leaks="$2"; shift ;;
    --report-format | --config) shift ;;
    --no-banner | --redact=100) ;;
    -*) echo "unknown flag: $1" >&2; exit 126 ;;
  esac
  shift
done
finding() {
  printf "{\"RuleID\": \"%s\", \"File\": \"%s\", \"StartLine\": %s, \"Secret\": \"s3cr3t-fixture-value\", \"Match\": \"key = s3cr3t-fixture-value\"}" "$@"
}
case "$FAKE_SCAN" in
  clean) printf "[]\n" >"$report"; exit 0 ;;
  findings)
    printf "[%s, %s]\n" "$(finding generic-api-key app.py 3)" "$(finding private-key id_rsa 1)" >"$report"
    exit "$leaks" ;;
  crash)
    printf "[%s]\n" "$(finding generic-api-key app.py 3)" >"$report"
    echo "fatal: could not read the next file" >&2
    exit 1 ;;
  broken) echo "fatal: could not open the source" >&2; exit 1 ;;
  garbled) printf "not json" >"$report"; exit "$leaks" ;;
esac'
}

# first_arg NAME: the first argument the stand-in NAME was given.
first_arg() {
  local first
  IFS= read -r first <"$TEST_TMPDIR/$1.argv"
  printf '%s\n' "$first"
}

# A stand-in trufflehog that keeps the contract its README states: one JSON object per
# result on stdout with --json; exit codes "0: No errors and no results were found",
# "1: An error was encountered. Sources may not have completed scans", "183: No errors
# were encountered, but results were found. Will only be returned if `--fail` flag is used."
#   clean     nothing, exit 0
#   findings  two results, exit 183 with --fail, 0 without
#   crash     one result, then an error: exit 1
fake_trufflehog() {
  stand_in trufflehog 'fail=0
for a; do [[ $a == --fail ]] && fail=1; done
result() {
  printf "{\"DetectorName\": \"%s\", \"Verified\": %s, \"Raw\": \"s3cr3t-fixture-value\", \"SourceMetadata\": {\"Data\": {\"Filesystem\": {\"file\": \"%s\", \"line\": %s}}}}\n" "$@"
}
case "$FAKE_SCAN" in
  clean) exit 0 ;;
  findings)
    result AWS true /src/a.env 2
    result Github false /src/b.txt 7
    ((fail)) && exit 183
    exit 0 ;;
  crash)
    result AWS true /src/a.env 2
    echo "error: scan aborted" >&2
    exit 1 ;;
esac'
}

@test "secret-scan: --help mentions tool selection (control)" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"gitleaks"* ]]
  [[ "$output" == *"trufflehog"* ]]
}

@test "secret-scan: nonexistent path exits 2 (control)" {
  run "$SCRIPT" --path /does/not/exist
  [ "$status" -eq 2 ]
  [[ "$output" == *"/does/not/exist"* ]]
}

@test "secret-scan: invalid --tool exits 2 naming the choices" {
  run "$SCRIPT" --path "$TEST_TMPDIR/src" --tool wrongtool
  [ "$status" -eq 2 ]
  [[ "$output" == *"wrongtool"*"gitleaks"* ]]
}

@test "secret-scan: an option given without its value exits 2 with a message" {
  run "$SCRIPT" --path
  [ "$status" -eq 2 ]
  [[ "$output" == *"--path requires a value"* ]]
}

@test "secret-scan: dry-run reports without scanning (control)" {
  fake_gitleaks
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/src" --dry-run \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "dry-run"'* ]]
  [ "$(argv_count gitleaks)" -eq 0 ]
}

@test "secret-scan: with neither scanner installed a run exits 2 with a report" {
  system_path python3
  PATH="$TEST_TMPDIR/sys" run "$SCRIPT" --path "$TEST_TMPDIR/src" \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"neither gitleaks nor trufflehog"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
}

@test "secret-scan: a clean scan runs gitleaks dir, redacted, on the absolute path, and exits 0" {
  fake_gitleaks
  cd "$TEST_TMPDIR"
  FAKE_SCAN=clean PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path src --tool gitleaks \
    --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"findings": 0'* ]]
  # README: "v8.19.0 introduced a change that deprecated `detect` and `protect`".
  [ "$(first_arg gitleaks)" = dir ]
  grep -qx -- '--redact=100' "$TEST_TMPDIR/gitleaks.argv"
  grep -qx -- "$TEST_TMPDIR/src" "$TEST_TMPDIR/gitleaks.argv"
}

@test "secret-scan: gitleaks findings are listed redacted, counted, and exit 1" {
  fake_gitleaks
  FAKE_SCAN=findings PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/src" \
    --tool gitleaks --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"generic-api-key app.py:3"* ]]
  [[ "$output" == *"private-key id_rsa:1"* ]]
  [[ "$output" != *"s3cr3t-fixture-value"* ]]
  # The findings file is deleted at exit, so nothing may point at it.
  [[ "$output" != *"_findings_"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"findings": 2'* ]]
}

@test "secret-scan: gitleaks that fails to run is exit 2, not a clean scan (control)" {
  fake_gitleaks
  FAKE_SCAN=broken PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/src" \
    --tool gitleaks
  [ "$status" -eq 2 ]
  [[ "$output" != *"no findings"* ]]
}

@test "secret-scan: gitleaks that errors after a finding is exit 2: the scan did not finish" {
  fake_gitleaks
  FAKE_SCAN=crash PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/src" \
    --tool gitleaks --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"did not finish"* ]]
  [[ "$output" == *"generic-api-key app.py:3"* ]]
  [[ "$output" != *"s3cr3t-fixture-value"* ]]
}

@test "secret-scan: a gitleaks report that cannot be read is exit 2 (control)" {
  fake_gitleaks
  FAKE_SCAN=garbled PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/src" \
    --tool gitleaks
  [ "$status" -eq 2 ]
  [[ "$output" != *"no findings"* ]]
}

@test "secret-scan: a clean trufflehog scan asks for --fail and exits 0" {
  fake_trufflehog
  FAKE_SCAN=clean PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/src" \
    --tool trufflehog --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  [ "$(first_arg trufflehog)" = filesystem ]
  grep -qx -- '--fail' "$TEST_TMPDIR/trufflehog.argv"
  grep -qx -- '--fail-on-scan-errors' "$TEST_TMPDIR/trufflehog.argv"
}

@test "secret-scan: trufflehog findings are listed redacted, counted, and exit 1" {
  fake_trufflehog
  FAKE_SCAN=findings PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/src" \
    --tool trufflehog --json-report="$TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"AWS /src/a.env:2 (verified)"* ]]
  [[ "$output" == *"Github /src/b.txt:7 (unverified)"* ]]
  [[ "$output" != *"s3cr3t-fixture-value"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"findings": 2'* ]]
}

@test "secret-scan: trufflehog that errors after a finding is exit 2: the scan did not finish" {
  fake_trufflehog
  FAKE_SCAN=crash PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/src" \
    --tool trufflehog
  [ "$status" -eq 2 ]
  [[ "$output" == *"did not finish"* ]]
  [[ "$output" == *"scan aborted"* ]]
}

@test "secret-scan: --verified-only passes --results=verified,unknown to trufflehog" {
  fake_trufflehog
  FAKE_SCAN=clean PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/src" \
    --tool trufflehog --verified-only
  [ "$status" -eq 0 ]
  grep -qx -- '--results=verified,unknown' "$TEST_TMPDIR/trufflehog.argv"
}

# A scanner that did not run, or did not finish, is never a clean scan or a findings count.
# Each case below, for each scanner: the command not found by the shell that started it
# (127), found but not executable (126), killed by a signal (bash reports 128 + the signal
# number: 137 for SIGKILL), and an exit with nothing written.

# broken_scanner NAME BODY: a stand-in NAME that only runs BODY.
broken_scanner() {
  stand_in "$1" "$2"
}

# scan_with TOOL: run the script with --tool TOOL on the stand-ins, with a report.
scan_with() {
  PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" --path "$TEST_TMPDIR/src" --tool "$1" \
    --json-report="$TEST_TMPDIR/r.json"
}

# assert_not_scanned TOOL STATUS: exit 2, the tool's status named, no clean or findings
# verdict, and a failure report.
assert_not_scanned() {
  [ "$status" -eq 2 ]
  [[ "$output" == *"$1 exited $2"* ]]
  [[ "$output" != *"no findings"* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"status": "failure"'* ]]
  [[ "$(cat "$TEST_TMPDIR/r.json")" != *'"findings": 0'* ]]
}

@test "secret-scan: a scanner that exits 127 (not found by its own launcher) is exit 2" {
  local tool
  for tool in gitleaks trufflehog; do
    broken_scanner "$tool" 'echo "exec: scanner-core: not found" >&2; exit 127'
    scan_with "$tool"
    assert_not_scanned "$tool" 127
  done
}

@test "secret-scan: a scanner that exits 126 (cannot execute) is exit 2" {
  local tool
  for tool in gitleaks trufflehog; do
    broken_scanner "$tool" 'echo "permission denied" >&2; exit 126'
    scan_with "$tool"
    assert_not_scanned "$tool" 126
  done
}

@test "secret-scan: a scanner killed by a signal is exit 2" {
  local tool
  for tool in gitleaks trufflehog; do
    broken_scanner "$tool" 'kill -KILL $$'
    scan_with "$tool"
    assert_not_scanned "$tool" 137
  done
}

@test "secret-scan: gitleaks that exits 0 having written no report is exit 2" {
  broken_scanner gitleaks 'exit 0'
  scan_with gitleaks
  [ "$status" -eq 2 ]
  [[ "$output" != *"no findings"* ]]
  [[ "$output" == *"report could not be read"* ]]
}

@test "secret-scan: gitleaks that exits 0 with an empty report file is exit 2" {
  # gitleaks writes a JSON array, "[]" when there is nothing (the fake above keeps that
  # contract); an empty file is not one.
  broken_scanner gitleaks 'while [[ $# -gt 0 ]]; do [[ $1 == --report-path ]] && : >"$2"; shift; done; exit 0'
  scan_with gitleaks
  [ "$status" -eq 2 ]
  [[ "$output" != *"no findings"* ]]
}

@test "secret-scan: a scanner that fails printing nothing at all is exit 2" {
  local tool
  for tool in gitleaks trufflehog; do
    broken_scanner "$tool" 'exit 2'
    scan_with "$tool"
    assert_not_scanned "$tool" 2
  done
}

@test "secret-scan: trufflehog exiting 0 with no output is its documented clean result (control)" {
  # trufflehog README, "Exit Codes": "0: No errors and no results were found"; with --json it
  # writes one object per result, so no result is no output.
  broken_scanner trufflehog 'exit 0'
  scan_with trufflehog
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/r.json")" == *'"findings": 0'* ]]
}
