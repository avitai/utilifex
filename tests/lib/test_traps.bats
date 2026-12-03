#!/usr/bin/env bats
# shellcheck disable=SC2034
# (bats variables read by sourced helpers; shellcheck cannot trace.)
# Unit tests for lib/bash/traps.sh.

load '../_helpers.bash'

setup() {
  utilifex_test_setup
  source_lib portable.sh
  source_lib log.sh
  source_lib traps.sh
}

teardown() { utilifex_test_teardown; }

# _record WORD: append WORD to $TEST_TMPDIR/order, a cleanup whose effect a test can read.
_record() { printf '%s\n' "$1" >>"$TEST_TMPDIR/order"; }

@test "cleanup_push then cleanup_run executes in LIFO order" {
  cleanup_push _record 1
  cleanup_push _record 2
  cleanup_push _record 3
  cleanup_run
  run cat "$TEST_TMPDIR/order"
  [ "$output" = $'3\n2\n1' ]
}

@test "cleanup_run clears the stack" {
  cleanup_push _record a
  cleanup_run
  cleanup_run # a no-op now
  run cat "$TEST_TMPDIR/order"
  [ "$output" = "a" ]
}

@test "a registered command keeps its words: an argument is never split or evaluated" {
  # The working directory is $TEST_TMPDIR, where an evaluated `touch MARKER` would write.
  local hostile="$TEST_TMPDIR/a b';touch MARKER;'"
  : >"$hostile"
  cleanup_push rm -f -- "$hostile"
  cleanup_run
  [ ! -e "$hostile" ]
  [ ! -e "$TEST_TMPDIR/MARKER" ]
}

@test "a path with a quote, a dollar and a newline is removed as a file name" {
  local dir="$TEST_TMPDIR/tmp\"\$(touch MARKER)"$'\n'"x"
  mkdir -p "$dir"
  cleanup_push rm -rf -- "$dir"
  cleanup_run
  [ ! -e "$dir" ]
  [ ! -e "$TEST_TMPDIR/MARKER" ]
}

@test "cleanup_push with no command is refused" {
  run cleanup_push
  [ "$status" -ne 0 ]
}

@test "a cleanup that fails is reported at WARN, the rest still run, the status is unchanged" {
  UTILIFEX_LOG_LEVEL=WARN
  cleanup_push _record first
  cleanup_push false
  cleanup_push _record last
  run cleanup_run
  [ "$status" -eq 0 ]
  assert_contains "$output" "[WARN] cleanup failed (exit 1): false"
  [ "$(cat "$TEST_TMPDIR/order")" = $'last\nfirst' ]
}

# _traps_demo BODY: a script under trap_init, written to $TEST_TMPDIR/traps-demo.sh. It makes a
# work directory, registers its removal, and then runs BODY. "$work" and "$TEST_TMPDIR" may be
# used in BODY.
_traps_demo() {
  cat >"$TEST_TMPDIR/traps-demo.sh" <<SCRIPT
set -Eeuo pipefail
source "$UTILIFEX_LIB_BASH/portable.sh"
source "$UTILIFEX_LIB_BASH/log.sh"
source "$UTILIFEX_LIB_BASH/traps.sh"
TEST_TMPDIR="$TEST_TMPDIR"
trap_init
work="\$TEST_TMPDIR/work"
mkdir -p "\$work"
cleanup_push rm -rf -- "\$work"
cleanup_push touch "\$TEST_TMPDIR/cleaned"
$1
SCRIPT
}

@test "trap_init runs the cleanup on a normal exit" {
  _traps_demo "exit 0"
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 0 ]
  [ -e "$TEST_TMPDIR/cleaned" ]
  [ ! -e "$TEST_TMPDIR/work" ]
}

@test "an unexpected command failure exits 2 and names the command's own status" {
  _traps_demo "sh -c 'exit 255'"
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 2 ]
  assert_contains "$output" "exit 255"
  [ -e "$TEST_TMPDIR/cleaned" ]
}

@test "a command failing with status 1 under trap_init also exits 2" {
  _traps_demo "false"
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 2 ]
  assert_contains "$output" "exit 1"
}

@test "an interrupt exits 130 after the cleanup" {
  _traps_demo 'kill -INT $$'
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 130 ]
  [ -e "$TEST_TMPDIR/cleaned" ]
}

@test "a TERM signal exits 130 after the cleanup" {
  _traps_demo 'kill -TERM $$'
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 130 ]
  [ -e "$TEST_TMPDIR/cleaned" ]
}

@test "an explicit exit status passes through the EXIT trap unchanged" {
  _traps_demo "exit 1"
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 1 ]
  [ -e "$TEST_TMPDIR/cleaned" ]
}

@test "a cleanup that fails at exit is reported and the exit status stays the script's" {
  _traps_demo 'cleanup_push false
exit 0'
  UTILIFEX_LOG_LEVEL=WARN run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 0 ]
  assert_contains "$output" "cleanup failed (exit 1): false"
  [ ! -e "$TEST_TMPDIR/work" ]
}

# With set -E the ERR trap is inherited by command substitutions, subshells and asynchronous
# commands (man bash, SHELL BUILTIN COMMANDS, set -E: "If set, any trap on ERR is inherited by
# shell functions, command substitutions, and commands executed in a subshell environment"), and
# such a child holds a copy of the cleanup stack. A failure in the child must end the child alone:
# the parent's work directory survives it, and the parent decides what the failure means.

# Each child below fails where set -e is not suspended, so its inherited ERR trap runs. Where the
# parent sees the child's status it fails too, through its own ERR trap, and must clean up once;
# where it does not see it, it must carry on with its work directory intact.

@test "a failure inside \$(...) whose status the parent does not see leaves the cleanup to it" {
  # The substitution's status is echo's, so only the child knows `false` failed.
  _traps_demo 'echo "value: [$(false; echo after)]"
[[ -d $work ]] && echo "work intact"'
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 0 ]
  assert_contains "$output" "value: []"
  assert_contains "$output" "work intact"
  [ -e "$TEST_TMPDIR/cleaned" ]
}

@test "a failure inside \$(...) the parent does not handle ends the parent with 2, cleaned once" {
  _traps_demo '_once() { echo once >>"$TEST_TMPDIR/runs"; }
cleanup_push _once
out="$(false)"
echo "not reached"'
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 2 ]
  [[ $output != *"not reached"* ]]
  [ "$(cat "$TEST_TMPDIR/runs")" = "once" ]
}

@test "a failure inside <(...) leaves the parent's cleanup to the parent" {
  _traps_demo 'while IFS= read -r line; do :; done < <(false; echo x)
[[ -d $work ]] && echo "work intact"'
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 0 ]
  assert_contains "$output" "work intact"
  [ -e "$TEST_TMPDIR/cleaned" ]
}

@test "a failure inside ( ... ) the parent does not handle ends the parent with 2, cleaned once" {
  _traps_demo '_once() { echo once >>"$TEST_TMPDIR/runs"; }
cleanup_push _once
( false )
echo "not reached"'
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 2 ]
  [[ $output != *"not reached"* ]]
  [ "$(cat "$TEST_TMPDIR/runs")" = "once" ]
}

@test "a failure in a background job leaves the parent's cleanup to the parent" {
  _traps_demo '{ false; echo "after the failure"; } &
wait "$!" || rc=$?
[[ -d $work ]] && echo "work intact"
echo "child status ${rc:-0}"'
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 0 ]
  assert_contains "$output" "work intact"
  assert_contains "$output" "child status 1"
  [[ $output != *"after the failure"* ]]
}

# What set -e does not see. The ERR trap is not run, and the shell does not exit, "if the failed
# command is part of the command list immediately following a while or until keyword, part of
# the test in an if statement, part of a command executed in a && or || list except the command
# following the final && or ||, any command in a pipeline but the last, or if the command's
# return value is being inverted using !" (man bash, trap, ERR). These tests document it: each
# failure is passed over and the script carries on.

@test "set -e passes over a failure in an if test, a && or || list, and under !" {
  local body
  for body in 'if false; then :; fi' 'false && :' 'false || :' '! false' '! true'; do
    _traps_demo "$body
echo reached"
    run bash "$TEST_TMPDIR/traps-demo.sh"
    [ "$status" -eq 0 ]
    assert_contains "$output" "reached"
  done
}

@test "set -e is off inside a function called from an if test (SC2310)" {
  _traps_demo 'f() { false; echo "inside, after the failure"; }
if f; then :; fi'
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 0 ]
  assert_contains "$output" "inside, after the failure"
}

@test "a failure in a pipeline's first stage is seen with pipefail, passed over without it" {
  # traps.sh does not set pipefail; every script's own `set -Eeuo pipefail` does.
  _traps_demo 'false | true
echo reached'
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 2 ]
  [[ $output != *reached* ]]
  _traps_demo 'set +o pipefail
false | true
echo reached'
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 0 ]
  assert_contains "$output" "reached"
}

# Signals, by the table in docs/style.md ("130 Interrupted") and shell convention (a process
# ended by signal N reports 128 + N, man bash, EXIT STATUS): HUP, INT and TERM all mean the run
# was interrupted before it finished, so each runs the cleanup, writes the report as a failure
# when one was asked for, and exits 130. A closed standard output (SIGPIPE, 13) is how a filter
# learns its reader has gone, as `yes | head -1` ends `yes`: the cleanup runs and the run exits
# 141, the status the shell gives a process SIGPIPE ended, with no message.

# _traps_report_demo BODY: _traps_demo with json.sh loaded and a report under way, written to
# $TEST_TMPDIR/r.json when the run ends early.
_traps_report_demo() {
  _traps_demo "source \"$UTILIFEX_LIB_BASH/json.sh\"
report_init demo lib
JSON_REPORT_PATH=\"$TEST_TMPDIR/r.json\"
$1"
}

@test "a HUP signal exits 130 after the cleanup" {
  _traps_demo 'kill -HUP $$'
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 130 ]
  [ -e "$TEST_TMPDIR/cleaned" ]
  [ ! -e "$TEST_TMPDIR/work" ]
}

@test "HUP, INT and TERM write the report as an interrupted failure" {
  local signal
  for signal in HUP INT TERM; do
    rm -f "$TEST_TMPDIR/r.json"
    _traps_report_demo "kill -$signal \$\$"
    run bash "$TEST_TMPDIR/traps-demo.sh"
    [ "$status" -eq 130 ]
    assert_contains "$(cat "$TEST_TMPDIR/r.json")" '"status": "failure"'
    assert_contains "$(cat "$TEST_TMPDIR/r.json")" '"exit_code": 130'
    assert_contains "$(cat "$TEST_TMPDIR/r.json")" "interrupted by SIG$signal"
  done
}

@test "an unexpected failure writes the report as a failure with exit 2" {
  _traps_report_demo "false"
  run bash "$TEST_TMPDIR/traps-demo.sh"
  [ "$status" -eq 2 ]
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" '"exit_code": 2'
}

# with_sigpipe DISPOSITION CMD...: CMD with SIGPIPE at its default or ignored, set here rather
# than inherited: a CI runner starts its jobs with SIGPIPE ignored, and "Signals ignored upon
# entry to the shell cannot be trapped or reset" (man bash, SIGNALS), so a test that took the
# runner's disposition would pass on one machine and fail on another. `trap '' PIPE` in a parent
# shell ignores it for the exec'd child; the default is set by Python's signal.signal(SIGPIPE,
# SIG_DFL) and an exec, or by GNU env's --default-signal=PIPE where there is no python3 (the
# Alpine and Debian containers).
with_sigpipe() {
  local disposition="$1"
  shift
  if [[ $disposition == ignored ]]; then
    bash -c 'trap "" PIPE; exec "$@"' _ "$@"
  elif command -v python3 >/dev/null; then
    python3 -c 'import os, signal, sys
signal.signal(signal.SIGPIPE, signal.SIG_DFL)
os.execvp(sys.argv[1], sys.argv[1:])' "$@"
  else
    env --default-signal=PIPE "$@"
  fi
}

@test "with SIGPIPE at its default, a closed standard output ends the run with 141, silently" {
  # bash's printf names the failed write itself ("write error: Broken pipe") only when the
  # signal does not end the run; here it does, and the library adds no line and no report.
  _traps_report_demo 'while :; do printf "line\n"; done'
  run with_sigpipe default bash -c 'bash "$1" | true; printf "status=%s" "${PIPESTATUS[0]}"' _ \
    "$TEST_TMPDIR/traps-demo.sh"
  assert_contains "$output" "status=141"
  [[ $output != *"[WARN]"* && $output != *"[ERROR]"* ]]
  [ -e "$TEST_TMPDIR/cleaned" ]
  [ ! -e "$TEST_TMPDIR/work" ]
  [ ! -e "$TEST_TMPDIR/r.json" ]
}

@test "with SIGPIPE ignored, a closed standard output is a write error: exit 2, after the cleanup" {
  # GNU coreutils, under an ignored SIGPIPE: `seq 1 2000000 | <a reader that stops>` prints
  # "seq: write error: Broken pipe" and exits with its failure status. No signal arrives, the
  # write fails with EPIPE like any failed write, and the run ends as one that could not do its
  # job: status 2, the shell's own message, the report written as a failure.
  _traps_report_demo 'while :; do printf "line\n"; done'
  run with_sigpipe ignored bash -c 'bash "$1" | true; printf "status=%s" "${PIPESTATUS[0]}"' _ \
    "$TEST_TMPDIR/traps-demo.sh"
  assert_contains "$output" "status=2"
  assert_contains "$output" "Broken pipe"
  [ -e "$TEST_TMPDIR/cleaned" ]
  [ ! -e "$TEST_TMPDIR/work" ]
  assert_contains "$(cat "$TEST_TMPDIR/r.json")" '"exit_code": 2'
}
