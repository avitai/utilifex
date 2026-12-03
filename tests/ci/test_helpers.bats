#!/usr/bin/env bats
#
# What tests/_helpers.bash gives every bats test.

load '../_helpers'

setup() { utilifex_test_setup; }

teardown() { utilifex_test_teardown; }

# A hung test fails instead of hanging the suite: tests/_helpers.bash sets BATS_TEST_TIMEOUT
# ("the number of seconds after which a test (including setup) will be aborted and marked as
# failed", man 7 bats). A short limit is given to a test file that only sleeps.
@test "a test that outlives BATS_TEST_TIMEOUT fails, marked as a timeout" {
  # Written with printf: bats would rewrite a line of this file that starts with the keyword.
  printf "load '%s'\n%s\n" "$BATS_TEST_DIRNAME/../_helpers.bash" \
    '@''test "hangs" { sleep 30; }' >"$TEST_TMPDIR/hangs.bats"
  # $BATS_ROOT/bin/bats: inside a test, `bats` on PATH is bats-core's internal libexec one. A
  # clean environment: the outer run's BATS_* variables would steer the inner one.
  run env -i PATH="$PATH" HOME="$HOME" BATS_TEST_TIMEOUT=1 "$BATS_ROOT/bin/bats" \
    "$TEST_TMPDIR/hangs.bats"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not ok 1 hangs # timeout after 1s"* ]]
}

@test "the helpers give every test a limit by default" {
  run env -u BATS_TEST_TIMEOUT bash -c '. "$1/_helpers.bash"; printf "%s\n" "$BATS_TEST_TIMEOUT"' _ \
    "$BATS_TEST_DIRNAME/.."
  [ "$status" -eq 0 ]
  [ "$output" -gt 0 ]
}

# The check a run of the whole bats suite makes before its first test (tests/setup_suite.bash):
# the development prerequisites the bats tests drive on this platform, checked by the code
# `make setup-check` runs. A machine that lacks them is a PATH holding a bash that reports 3.2
# and nothing else; the check runs in the project's environment, found by its own path.

# on_a_bare_machine CMD...: CMD with only $TEST_TMPDIR/bin on PATH.
on_a_bare_machine() {
  local PATH="$TEST_TMPDIR/bin"
  "$@"
}

@test "the suite check refuses a machine without jq and a current bash, naming each remedy" {
  stand_in bash 'printf "3.2\n"'
  run on_a_bare_machine utilifex_check_prerequisites bats
  [ "$status" -eq 1 ]
  [[ "$output" == *"MISSING  bash: found 3.2, needs 4.3 or later"* ]]
  [[ "$output" == *"MISSING  jq: not found"* ]]
  [[ "$output" =~ install:\ [^[:cntrl:]]*\ jq ]]
  [[ "$output" == *"make setup-check"* ]]
  # restic is no tool of the bats tests: the pytest suite's, and not asked of this one.
  [[ "$output" != *"restic"* ]]
}

@test "a run of the whole suite makes the check before its first test" {
  stand_in bash 'printf "3.2\n"'
  . "$BATS_TEST_DIRNAME/../setup_suite.bash"
  run on_a_bare_machine setup_suite
  [ "$status" -eq 1 ]
  [[ "$output" == *"MISSING  jq: not found"* ]]
}

@test "without the project's environment the suite check names the command that builds it" {
  run env UTILIFEX_REPO_ROOT="$TEST_TMPDIR" "$BASH" -c \
    '. "$1"; UTILIFEX_REPO_ROOT="$2"; utilifex_check_prerequisites bats' _ \
    "$BATS_TEST_DIRNAME/../_helpers.bash" "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"make venv install-dev"* ]]
}
