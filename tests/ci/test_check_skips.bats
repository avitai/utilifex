#!/usr/bin/env bats
#
# .github/scripts/check-skips.sh reads a bats TAP report or pytest -rs output and fails when a
# test skipped because a tool is missing, so a runner without the tool cannot pass for one that
# ran the test. The skips it allows are exactly: "Linux only" off Linux, and "TOOL IS installed;
# this test only runs on hosts without TOOL" where TOOL is installed. Nothing else: a test that
# needs a bash of 4.3 or later, or restic, requires it and fails without it, naming the remedy.

load '../_helpers'

setup() {
  utilifex_test_setup
  CHECK="$BATS_TEST_DIRNAME/../../.github/scripts/check-skips.sh"
}

teardown() { utilifex_test_teardown; }

@test "a report with no skips passes" {
  run bash "$CHECK" <<< $'1..2\nok 1 one\nok 2 two'
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 tests, 0 skipped"* ]]
}

@test "a test that runs only where its tool is absent may skip" {
  run bash "$CHECK" <<< $'1..2\nok 1 one\nok 2 two # skip bash IS installed; this test only runs on hosts without bash'
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 tests, 1 skipped"* ]]
}

@test "a test skipped for want of a tool fails the check and is named" {
  run bash "$CHECK" <<< $'1..2\nok 1 one\nok 2 snapshot writes a report # skip jq not installed'
  [ "$status" -eq 1 ]
  [[ "$output" == *"snapshot writes a report # skip jq not installed"* ]]
}

@test "an empty report fails: nothing ran" {
  run bash "$CHECK" <<< ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"no test results"* ]]
}

# A `uname` that reports another system, ahead of the real one on PATH.
as_system() {
  stand_in uname "$(printf 'echo %s\n' "$1")"
  PATH="$TEST_TMPDIR/bin:$PATH"
}

@test "off Linux, a test of what only Linux has may skip" {
  as_system Darwin
  run bash "$CHECK" <<< $'1..2\nok 1 one\nok 2 reads /proc # skip Linux only'
  [ "$status" -eq 0 ]
}

@test "on Linux, a Linux-only test may not skip" {
  as_system Linux
  run bash "$CHECK" <<< $'1..2\nok 1 one\nok 2 reads /proc # skip Linux only'
  [ "$status" -eq 1 ]
  [[ "$output" == *"reads /proc"* ]]
}

@test "off Linux, a missing tool still fails the check" {
  as_system Darwin
  run bash "$CHECK" <<< $'1..2\nok 1 one\nok 2 copies # skip rclone not installed'
  [ "$status" -eq 1 ]
}

@test "a skip for hosts without a tool fails where that tool is missing too" {
  # The skip says the tool is present; on a runner without it the test skipped for want of it.
  run bash "$CHECK" <<< $'1..1\nok 1 two # skip only runs on hosts without no-such-tool-here'
  [ "$status" -eq 1 ]
  [[ "$output" == *"no-such-tool-here"* ]]
}

@test "a skip that only mentions hosts without a tool in passing fails" {
  run bash "$CHECK" <<< $'1..1\nok 1 two # skip jq not installed (only runs on hosts without bash)'
  [ "$status" -eq 1 ]
}

# The skip a test once made where bash was older than 4.3: refused there too, as any other skip
# for want of a tool. A bash stand-in that reports 3.2 is first on PATH.
FLOOR_SKIP='only runs where bash is 4.3 or later, which lib/bash needs; make setup-check says how to get it'

@test "a skip for a bash older than 4.3 fails the check, where bash is older too" {
  stand_in bash 'echo 3 2'
  run env PATH="$TEST_TMPDIR/bin:$PATH" "$BASH" "$CHECK" <<< $'1..1\nok 1 two # skip '"$FLOOR_SKIP"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$FLOOR_SKIP"* ]]
}

# pytest -rs: a "SKIPPED [N] FILE:LINE: REASON" line for each skip, and a summary line.
pytest_report() {
  printf '%s\n' "tests/x.py ..s.                                     [100%]" \
    "=========================== short test summary info ============================" \
    "$@" "=================== 3 passed, ${#} skipped in 0.12s ===================="
}

@test "pytest: a run with no skips passes" {
  run bash "$CHECK" <<< "$(pytest_report)"
  [ "$status" -eq 0 ]
}

@test "pytest: a test skipped because restic is not installed fails the check" {
  run bash "$CHECK" <<< "$(pytest_report 'SKIPPED [1] tests/scripts/backup/test_restore_drill.py:395: restic not installed')"
  [ "$status" -eq 1 ]
  [[ "$output" == *"restic not installed"* ]]
}

@test "pytest: off Linux, a Linux-only test may skip; on Linux it may not" {
  as_system Darwin
  run bash "$CHECK" <<< "$(pytest_report 'SKIPPED [2] tests/job/support.py:27: Linux only')"
  [ "$status" -eq 0 ]
  as_system Linux
  run bash "$CHECK" <<< "$(pytest_report 'SKIPPED [2] tests/job/support.py:27: Linux only')"
  [ "$status" -eq 1 ]
}

@test "pytest: a skip for a bash older than 4.3 fails the check, where bash is older too" {
  stand_in bash 'echo 3 2'
  run env PATH="$TEST_TMPDIR/bin:$PATH" "$BASH" "$CHECK" \
    <<< "$(pytest_report "SKIPPED [5] tests/lib/test_report_parity.py:85: $FLOOR_SKIP")"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$FLOOR_SKIP"* ]]
}

# Each allowed reason is matched whole, anchored at both ends: a reason that ends with an allowed
# phrase ("jq missing; only runs on hosts without bash") once passed because bash was installed.

@test "a reason that ends like the hosts-without form but says a tool is missing fails" {
  run bash "$CHECK" <<< $'1..1\nok 1 two # skip jq missing; only runs on hosts without bash'
  [ "$status" -eq 1 ]
  [[ "$output" == *"jq missing"* ]]
}

@test "the hosts-without form names one tool twice, the same one" {
  run bash "$CHECK" <<< $'1..1\nok 1 two # skip bash IS installed; this test only runs on hosts without sh'
  [ "$status" -eq 1 ]
}

@test "a reason with words before or after Linux only fails" {
  stand_in uname 'echo Darwin'
  run env PATH="$TEST_TMPDIR/bin:$PATH" bash "$CHECK" <<< $'1..1\nok 1 two # skip jq missing, Linux only'
  [ "$status" -eq 1 ]
}

# pytest -rsx adds an "XFAIL [N] FILE::TEST - REASON" line for each expected failure. A test
# that is expected to fail is a test that does not run as a check: the run refuses any.

@test "pytest: an expected failure fails the check and is named" {
  run bash "$CHECK" <<< "$(printf '%s\n' "tests/x.py ..x.  [100%]" \
    "=========================== short test summary info ============================" \
    "XFAIL tests/x.py::test_y - flaky" \
    "=================== 3 passed, 1 xfailed in 0.12s ====================")"
  [ "$status" -eq 1 ]
  [[ "$output" == *"test_y"* ]]
}
