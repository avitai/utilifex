#!/usr/bin/env bats
# shellcheck disable=SC2034
# (bats variables read by sourced helpers; shellcheck cannot trace.)
# Unit tests for lib/bash/json.sh: emission + schema parity targets.

load '../_helpers.bash'

setup() {
  utilifex_test_setup
  source_all
  SCRIPT_DIR="$TEST_TMPDIR"
  log_init "demo"
}

teardown() { utilifex_test_teardown; }

# The report is read back with jq, as the suite reads every report (test_log.bats, the script
# tests): jq is a development prerequisite, `make setup-check` names it, and a test does not skip
# for want of a tool (.github/scripts/check-skips.sh). Without jq these tests fail, saying so.

@test "json_escape escapes backslash, quote, newline" {
  out="$(json_escape 'a\b"c
d')"
  [ "$out" = 'a\\b\"c\nd' ]
}

# The clock is read through now_iso and now_epoch (portable.sh), which hold date(1)'s output to
# its shape: a date that exits 0 printing nothing never becomes `"started_at": ""` or reaches
# the arithmetic of duration_seconds.

@test "report_init returns 1, starting no report, when date exits 0 and prints nothing" {
  stand_in date 'exit 0'
  local rc=0
  PATH="$TEST_TMPDIR/bin:$PATH" report_init demo lib 2>"$TEST_TMPDIR/err" || rc=$?
  assert_equal "$rc" 1
  assert_contains "$(<"$TEST_TMPDIR/err")" 'date -u +%Y-%m-%dT%H:%M:%SZ printed ""'
  [ "$_REPORT_STATUS" != running ]
}

@test "report_finalize returns 1 and records a failure when the clock cannot be read at the end" {
  report_init demo lib
  stand_in date 'printf "noon\n"'
  local rc=0
  PATH="$TEST_TMPDIR/bin:$PATH" report_finalize success 0 2>/dev/null || rc=$?
  assert_equal "$rc" 1
  report_emit "$TEST_TMPDIR/r.json"
  run jq -r '[.status, .exit_code, .ended_at, (.errors | join(";"))] | @tsv' "$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  assert_equal "$output" "$(printf 'failure\t2\t\tcould not read the clock at the end of the run')"
}

@test "fail writes a valid report, as a failure, when the clock breaks before the end" {
  stand_in date 'exit 0'
  run bash -c '. "$1/portable.sh"; . "$1/log.sh"; . "$1/traps.sh"; . "$1/json.sh"
    trap_init; report_init demo lib; PATH="$2:$PATH"; JSON_REPORT_PATH="$3"
    fail "could not do it"' _ "$UTILIFEX_LIB_BASH" "$TEST_TMPDIR/bin" "$TEST_TMPDIR/r.json"
  [ "$status" -eq 2 ]
  run jq -r '[.status, .exit_code, (.errors | join(";"))] | @tsv' "$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
  assert_equal "$output" "$(printf 'failure\t2\tcould not do it;could not read the clock at the end of the run')"
}

@test "report emits valid JSON parsed by jq" {
  report_init "demo" "lib"
  report_set_param src "/from"
  report_set_param dst "/to"
  report_set_count files 42
  report_set_count bytes 1024
  report_add_warning "look here"
  report_finalize success 0
  report_emit "$TEST_TMPDIR/r.json"
  run jq . "$TEST_TMPDIR/r.json"
  [ "$status" -eq 0 ]
}

@test "emitted JSON contains required v1 schema fields" {
  report_init "demo" "lib"
  report_finalize success 0
  report_emit "$TEST_TMPDIR/r.json"
  for field in schema_version name category version started_at ended_at \
    duration_seconds exit_code status host os user log_file \
    params counts errors warnings; do
    if ! jq -e "has(\"$field\")" "$TEST_TMPDIR/r.json" > /dev/null; then
      printf 'missing field: %s\n' "$field" >&2
      return 1
    fi
  done
}

@test "schema_version is exactly 1" {
  report_init "demo" "lib"
  report_finalize success 0
  report_emit "$TEST_TMPDIR/r.json"
  out="$(jq -r '.schema_version' "$TEST_TMPDIR/r.json")"
  [ "$out" = "1" ]
}

@test "report_add_error and report_add_warning populate arrays" {
  report_init "demo" "lib"
  report_add_error "boom"
  report_add_warning "careful"
  report_finalize failure 2
  report_emit "$TEST_TMPDIR/r.json"
  [ "$(jq -r '.errors[0]' "$TEST_TMPDIR/r.json")" = "boom" ]
  [ "$(jq -r '.warnings[0]' "$TEST_TMPDIR/r.json")" = "careful" ]
  [ "$(jq -r '.exit_code' "$TEST_TMPDIR/r.json")" = "2" ]
  [ "$(jq -r '.status' "$TEST_TMPDIR/r.json")" = "failure" ]
}

@test "counts emit as numbers, not strings" {
  report_init "demo" "lib"
  report_set_count files 7
  report_finalize success 0
  report_emit "$TEST_TMPDIR/r.json"
  [ "$(jq -r '.counts.files | type' "$TEST_TMPDIR/r.json")" = "number" ]
}

@test "the repository version is found when the library is sourced by a relative path" {
  run bash -c 'cd "$1" && . lib/bash/portable.sh && . lib/bash/json.sh && . lib/bash/args.sh &&
    printf "%s %s\n" "$(_utilifex_repo_version)" "$(_args_resolve_version)"' _ "$UTILIFEX_REPO_ROOT"
  [ "$status" -eq 0 ]
  local v
  v="$(<"$UTILIFEX_REPO_ROOT/VERSION")"
  assert_equal "$output" "$v $v"
}
