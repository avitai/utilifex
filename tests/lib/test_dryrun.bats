#!/usr/bin/env bats
# shellcheck disable=SC2034
# (bats variables read by sourced helpers; shellcheck cannot trace.)
# Unit tests for lib/bash/dryrun.sh.

load '../_helpers.bash'

setup() {
  utilifex_test_setup
  source_lib portable.sh
  source_lib log.sh
  source_lib dryrun.sh
  SCRIPT_DIR="$TEST_TMPDIR"
  log_init "demo"
}

teardown() { utilifex_test_teardown; }

@test "would_run is false by default" {
  run would_run
  [ "$status" -eq 1 ]
}

@test "would_run is true when DRY_RUN=1" {
  DRY_RUN=1
  run would_run
  [ "$status" -eq 0 ]
}

@test "xrun() executes commands when DRY_RUN=0" {
  DRY_RUN=0
  run xrun touch "$TEST_TMPDIR/marker"
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/marker" ]
}

@test "xrun() echoes but does NOT execute when DRY_RUN=1" {
  DRY_RUN=1
  UTILIFEX_LOG_LEVEL=INFO
  run xrun touch "$TEST_TMPDIR/no-marker"
  [ "$status" -eq 0 ]
  [ ! -f "$TEST_TMPDIR/no-marker" ]
  [[ "$output" == *DRY-RUN* ]]
}

@test "would_run never evaluates DRY_RUN from the environment" {
  # A value that is not 0 reads as a dry run (dry_run_validate refuses it earlier in a script).
  DRY_RUN="a[\$(touch $TEST_TMPDIR/evaluated)]"
  run would_run
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/evaluated" ]
}

# DRY_RUN from the environment means one thing in both languages: "1" is a dry run, "0", empty or
# unset a real one, and anything else a usage error (exit 2) before any work, so "true" never
# runs for real in bash where Python would read it as a dry run. -n / --dry-run always wins.

# parse_with ENV_VALUE ARG...: run args_parse_common in a child bash with DRY_RUN=ENV_VALUE, then
# print DRY_RUN and whether would_run holds.
parse_with() {
  local value="$1"
  shift
  DRY_RUN="$value" bash -c '
    set -Eeuo pipefail
    . "$1/portable.sh"; . "$1/log.sh"; . "$1/dryrun.sh"; . "$1/args.sh"
    shift
    args_parse_common "$@"
    printf "DRY_RUN=%s " "$DRY_RUN"
    if would_run; then echo dry; else echo real; fi' _ "$UTILIFEX_LIB_BASH" "$@"
}

@test "args_parse_common refuses a DRY_RUN that is not 0 or 1, naming it, with exit 2" {
  local value
  for value in true yes on TRUE 2 ' 1' false no; do
    run parse_with "$value"
    [ "$status" -eq 2 ]
    assert_contains "$output" "DRY_RUN"
    assert_contains "$output" "\"$value\""
  done
}

@test "args_parse_common takes DRY_RUN 1 as a dry run and 0, empty or unset as a real one" {
  run parse_with 1
  assert_equal "$output" "DRY_RUN=1 dry"
  run parse_with 0
  assert_equal "$output" "DRY_RUN=0 real"
  run parse_with ""
  assert_equal "$output" "DRY_RUN=0 real"
}

@test "--dry-run on the command line wins over DRY_RUN=0" {
  run parse_with 0 --dry-run
  assert_equal "$output" "DRY_RUN=1 dry"
}

@test "would_run treats any value but 0 as a dry run, should a script skip the check" {
  DRY_RUN=true
  would_run
  DRY_RUN=0
  run would_run
  [ "$status" -eq 1 ]
}
