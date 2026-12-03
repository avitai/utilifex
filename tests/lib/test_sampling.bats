#!/usr/bin/env bats
# Unit tests for lib/bash/sampling.sh. sleep is a stand-in that records its argument, so no
# test waits and none reads a clock.

load '../_helpers.bash'

setup() {
  utilifex_test_setup
  source_all
  source_lib sampling.sh
  stand_in sleep
  PATH="$TEST_TMPDIR/bin:$PATH"
  CALLS=()
}

teardown() { utilifex_test_teardown; }

record() { CALLS+=("$1"); }

@test "sampling_run takes floor(DURATION / INTERVAL) + 1 samples, sleeping between them only" {
  sampling_run 5 0.5 record
  assert_equal "${#CALLS[@]}" 11
  assert_equal "${CALLS[0]} ${CALLS[10]}" "1 11"
  assert_equal "$(argv_count sleep)" 10
  assert_equal "$(LC_ALL=C sort -u "$TEST_TMPDIR/sleep.argv" | tr '\n' ' ')" "--end-- 0.5 "
}

@test "a quotient binary floating point puts just below a whole number still counts it" {
  sampling_run 0.3 0.1 record
  assert_equal "${#CALLS[@]}" 4
}

@test "a duration of 0, or one shorter than the interval, takes one sample and never sleeps" {
  sampling_run 0 1 record
  assert_equal "${#CALLS[@]}" 1
  sampling_run 1 2 record
  assert_equal "${#CALLS[@]}" 2
  assert_equal "$(argv_count sleep)" 0
}

@test "a callback that sets SAMPLING_STOPPED=1 ends the run after that sample" {
  stop_at_two() {
    CALLS+=("$1")
    # shellcheck disable=SC2034 # sampling_run reads it after each callback
    ((${#CALLS[@]} < 2)) || SAMPLING_STOPPED=1
  }
  sampling_run 10 1 stop_at_two
  assert_equal "${#CALLS[@]}" 2
  assert_equal "$(argv_count sleep)" 1
}

@test "sampling_validate accepts decimal seconds and refuses a zero interval, naming the option" {
  sampling_validate 1.5 .5
  run sampling_validate 5 0.0
  [ "$status" -eq 2 ]
  assert_contains "$output" "--interval must be more than 0"
  run sampling_validate 5s 1
  [ "$status" -eq 2 ]
  assert_contains "$output" "--duration must be a number of seconds, got: 5s"
  run sampling_validate 5 -1
  [ "$status" -eq 2 ]
  assert_contains "$output" "--interval must be a number of seconds, got: -1"
}

@test "sampling_validate never evaluates either value" {
  run sampling_validate "x[\$(touch $TEST_TMPDIR/ran)]" 1
  [ "$status" -eq 2 ]
  run sampling_validate 1 "x[\$(touch $TEST_TMPDIR/ran)]"
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_TMPDIR/ran" ]
}
