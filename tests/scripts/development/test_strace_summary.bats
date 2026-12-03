#!/usr/bin/env bats
# shellcheck disable=SC2034
# Tests for scripts/development/strace-summary.sh.
#
# Most tests use a stand-in strace that writes, to the file given with -o, the summary table
# `strace -c -f -o FILE -- ls /nonexistent-dir` wrote with strace 6.8 on the development host
# (header, dashed rule, one row per syscall, dashed rule, total), then exits with the traced
# command's status, as strace does ("strace exits with the same exit status" as the command,
# man strace, EXIT STATUS). One test runs the real strace (installed on the CI runner).

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/development/strace-summary.sh"
  REPORT="$TEST_TMPDIR/r.json"
  export UTILIFEX_LOG_FILE="$TEST_TMPDIR/strace-summary.log"
  cat >"$TEST_TMPDIR/table.txt" <<'TABLE'
% time     seconds  usecs/call     calls    errors syscall
------ ----------- ----------- --------- --------- ----------------
 31.25    0.000120           3        39        31 openat
 22.14    0.000085           4        19           mmap
  7.81    0.000030           4         7           read
  4.17    0.000016           8         2         2 statx
  0.00    0.000000           0         1           execve
------ ----------- ----------- --------- --------- ----------------
100.00    0.000251           3        68        33 total
TABLE
}

teardown() { utilifex_test_teardown; }

# stand_in_strace EXIT [TABLE]: writes TABLE (default the one above) to -o FILE, exits EXIT.
stand_in_strace() {
  local table="${2:-$TEST_TMPDIR/table.txt}"
  stand_in strace "$(printf 'printf "%%s\\n" "$@" >"%s"
while (($#)); do [[ $1 == -o ]] && out="$2"; shift; done
cat "%s" >"$out"
exit %s\n' "$TEST_TMPDIR/strace.args" "$table" "$1")"
}

summary() { PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" "$@"; }

# no_log_directory: the log directory cannot be created (XDG_STATE_HOME is a regular file), as
# for a user whose state directory is read-only or full. The outputs must not depend on it.
no_log_directory() {
  unset UTILIFEX_LOG_FILE
  printf 'not a directory\n' >"$TEST_TMPDIR/state-file"
  export XDG_STATE_HOME="$TEST_TMPDIR/state-file"
}

# traced_command: the words strace was given after its own `--`, one per line.
traced_command() {
  local line seen=0
  while IFS= read -r line; do
    if ((seen)); then printf '%s\n' "$line"; fi
    [[ $line != -- ]] || seen=1
  done <"$TEST_TMPDIR/strace.args"
}

# o_argument: the word strace was given after -o.
o_argument() {
  local line next=0
  while IFS= read -r line; do
    if ((next)); then
      printf '%s\n' "$line"
      return 0
    fi
    [[ $line != -o ]] || next=1
  done <"$TEST_TMPDIR/strace.args"
}

@test "strace-summary: --help mentions usage" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--attach"* ]]
  [[ "$output" == *"--top"* ]]
}

@test "strace-summary: --help says the universal flags come before the command" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"before the command"* ]]
  [[ "$output" == *"sort -n"* ]]
}

# The PATH holds the base tools and no strace, so this runs the same on a host that has one.
@test "strace-summary: missing strace causes early failure" {
  system_path
  PATH="$TEST_TMPDIR/sys" run "$SCRIPT" -- ls /
  [ "$status" -eq 2 ]
  [[ "$output" == *"strace"* ]]
}

@test "strace-summary: the table's rows are counted and the total row is not a syscall" {
  stand_in_strace 0
  summary --json-report="$REPORT" -- ls /
  [ "$status" -eq 0 ]
  [ "$(jq -r .counts.syscalls_observed "$REPORT")" = 5 ]
  [ "$(jq -r .counts.total_calls "$REPORT")" = 68 ]
  [ "$(jq -r .counts.total_errors "$REPORT")" = 33 ]
  [ "$(jq -r .status "$REPORT")" = success ]
}

@test "strace-summary: a total row of 0.00 seconds is still the total" {
  sed 's/^100\.00    0\.000251/  0.00    0.000000/' "$TEST_TMPDIR/table.txt" >"$TEST_TMPDIR/zero.txt"
  stand_in_strace 0 "$TEST_TMPDIR/zero.txt"
  summary --json-report="$REPORT" -- ls /
  [ "$status" -eq 0 ]
  [ "$(jq -r .counts.syscalls_observed "$REPORT")" = 5 ]
  [[ "$output" != *" total "* ]]
}

@test "strace-summary: the traced command's exit status is recorded, not hidden" {
  stand_in_strace 2
  summary --json-report="$REPORT" -- ls /nonexistent-dir
  [ "$status" -eq 0 ]
  [ "$(jq -r .counts.command_exit "$REPORT")" = 2 ]
  [[ "$(jq -r '.warnings | join(" ")' "$REPORT")" == *"exited 2"* ]]
}

@test "strace-summary: --top limits each table" {
  stand_in_strace 0
  UTILIFEX_LOG_LEVEL=INFO summary --top 2 -- ls /
  [ "$status" -eq 0 ]
  [[ "$output" == *"openat"* ]]
  [[ "$output" != *"execve"* ]]
}

@test "strace-summary: dry-run reports without invoking strace" {
  stand_in_strace 0
  summary --dry-run --json-report="$REPORT" -- ls /
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/strace.args" ]
  [ "$(jq -r .status "$REPORT")" = dry-run ]
}

@test "strace-summary: an existing --raw file is not overwritten" {
  stand_in_strace 0
  printf 'earlier capture\n' >"$TEST_TMPDIR/raw.txt"
  summary --raw "$TEST_TMPDIR/raw.txt" -- ls /
  [ "$status" -eq 2 ]
  [ "$(cat "$TEST_TMPDIR/raw.txt")" = "earlier capture" ]
  [ ! -e "$TEST_TMPDIR/strace.args" ]
}

@test "strace-summary: --raw keeps the capture at a new path" {
  stand_in_strace 0
  summary --raw "$TEST_TMPDIR/new raw.txt" -- ls /
  [ "$status" -eq 0 ]
  cmp "$TEST_TMPDIR/table.txt" "$TEST_TMPDIR/new raw.txt"
}

@test "strace-summary: --raw is written when the log directory cannot be" {
  stand_in_strace 0
  no_log_directory
  summary --raw "$TEST_TMPDIR/raw.txt" --json-report="$REPORT" -- ls /
  [ "$status" -eq 0 ]
  cmp "$TEST_TMPDIR/table.txt" "$TEST_TMPDIR/raw.txt"
  [ "$(jq -r .params.raw "$REPORT")" = "$TEST_TMPDIR/raw.txt" ]
}

@test "strace-summary: without --raw the summary needs no log directory and keeps no file" {
  stand_in_strace 0
  no_log_directory
  mkdir "$TEST_TMPDIR/tmp" "$TEST_TMPDIR/work"
  cd "$TEST_TMPDIR/work"
  TMPDIR="$TEST_TMPDIR/tmp" summary --json-report="$REPORT" -- ls /
  [ "$status" -eq 0 ]
  [ "$(jq -r .counts.syscalls_observed "$REPORT")" = 5 ]
  [ -z "$(ls -A "$TEST_TMPDIR/tmp")" ]
  [ -z "$(ls -A "$TEST_TMPDIR/work")" ]
}

@test "strace-summary: a --raw in a missing directory is refused before strace runs" {
  stand_in_strace 0
  summary --raw "$TEST_TMPDIR/missing/raw.txt" -- ls /
  [ "$status" -eq 2 ]
  [[ "$output" == *"missing"* ]]
  [ ! -e "$TEST_TMPDIR/strace.args" ]
}

# man strace, -o: "If the argument begins with '|' or '!', the rest of the argument is treated
# as a command and all output is piped to it." A --raw is a file name, never a command.
@test "strace-summary: a --raw starting with | or ! is a file, never a command for strace" {
  stand_in_strace 0
  summary --raw '|touch piped' -- ls /
  [ "$status" -eq 0 ]
  [[ "$(o_argument)" == ./* ]]
  cmp "$TEST_TMPDIR/table.txt" "$TEST_TMPDIR/|touch piped"
  summary --raw '!touch banged' -- ls /
  [ "$status" -eq 0 ]
  [[ "$(o_argument)" == ./* ]]
  cmp "$TEST_TMPDIR/table.txt" "$TEST_TMPDIR/!touch banged"
}

# A value that starts with "-" is the option's value, never a flag (docs/style.md, "Universal
# CLI flags").
@test "strace-summary: --raw takes a value that starts with a dash" {
  stand_in_strace 0
  summary --raw -h -- ls /
  [ "$status" -eq 0 ]
  [[ "$output" != *"Usage:"* ]]
  cmp "$TEST_TMPDIR/table.txt" "$TEST_TMPDIR/-h"
}

@test "strace-summary: --attach, --duration and --top given a dash value are refused" {
  linux_only
  stand_in_strace 0
  summary --attach -h --duration 1
  [ "$status" -eq 2 ]
  assert_contains "$output" 'option --attach: "-h" is not a whole number'
  summary --attach "$$" --duration --version
  [ "$status" -eq 2 ]
  assert_contains "$output" 'option --duration: "--version" is not a number'
  summary --top -n -- ls /
  [ "$status" -eq 2 ]
  assert_contains "$output" 'option --top: "-n" is not a whole number'
  [ ! -e "$TEST_TMPDIR/strace.args" ]
}

@test "strace-summary: strace that traces nothing is a failure" {
  # As strace does when an attach is refused: a message on stderr, no -o output, exit 1.
  stand_in strace "$(printf 'echo "strace: attach: ptrace(PTRACE_SEIZE, 1): Operation not permitted" >&2\nexit 1\n')"
  summary --json-report="$REPORT" -- ls /
  [ "$status" -eq 2 ]
  [ "$(jq -r .status "$REPORT")" = failure ]
  # Nothing traced, nothing kept: no empty file is left at --raw.
  summary --raw "$TEST_TMPDIR/raw.txt" -- ls /
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_TMPDIR/raw.txt" ]
}

@test "strace-summary: output with no summary table exits 2" {
  printf 'strace: something else entirely\n' >"$TEST_TMPDIR/junk.txt"
  stand_in_strace 0 "$TEST_TMPDIR/junk.txt"
  summary --json-report="$REPORT" -- ls /
  [ "$status" -eq 2 ]
}

@test "strace-summary: --attach needs --duration, and --duration needs --attach" {
  linux_only
  run "$SCRIPT" --attach "$$"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--duration"* ]]
  run "$SCRIPT" --duration 1 -- ls /
  [ "$status" -eq 2 ]
}

@test "strace-summary: --attach with a command, a bad PID or a bad number exits 2" {
  linux_only
  run "$SCRIPT" --attach "$$" --duration 1 -- ls /
  [ "$status" -eq 2 ]
  run "$SCRIPT" --attach abc --duration 1
  [ "$status" -eq 2 ]
  run "$SCRIPT" --attach 999999999 --duration 1
  [ "$status" -eq 2 ]
  run "$SCRIPT" --top 0 -- ls /
  [ "$status" -eq 2 ]
  run "$SCRIPT" --top
  [ "$status" -eq 2 ]
  [[ "$output" == *"--top requires a value"* ]]
}

@test "strace-summary: --attach traces the PID for the duration" {
  linux_only
  # This stand-in stays until it gets SIGTERM, a fatal signal an attached strace detaches on
  # (man strace, -I: "fatal signals are blocked while decoding syscall (default)" with -p),
  # then writes its table and exits 0, as strace with -p does when it attached. It waits at
  # most 100 times 0.1 s, then exits 3 with no table, so a script that never sends the signal
  # fails the test instead of waiting for it.
  stand_in strace "$(printf 'printf "%%s\\n" "$@" >"%s"
while (($#)); do [[ $1 == -o ]] && out="$2"; shift; done
trap '"'"'cat "%s" >"$out"; exit 0'"'"' TERM
for _ in {1..100}; do sleep 0.1; done
exit 3\n' "$TEST_TMPDIR/strace.args" "$TEST_TMPDIR/table.txt")"
  summary --attach "$$" --duration 1 --json-report="$REPORT"
  [ "$status" -eq 0 ]
  grep -qx -- "-p" "$TEST_TMPDIR/strace.args"
  grep -qx -- "$$" "$TEST_TMPDIR/strace.args"
  [ "$(jq -r .counts.syscalls_observed "$REPORT")" = 5 ]
}

@test "strace-summary: real run on ls produces a JSON report" {
  linux_only
  run "$SCRIPT" --top 3 --json-report="$REPORT" -- ls /
  [ "$status" -eq 0 ]
  [ "$(jq -r '.name' "$REPORT")" = "strace-summary" ]
  [ "$(jq -r '.counts.syscalls_observed' "$REPORT")" -gt 0 ]
  [ "$(jq -r '.counts.command_exit' "$REPORT")" = 0 ]
}

# The wrapped command starts at the first operand: getopt(3)'s "option processing stops as soon
# as a nonoption argument is encountered", the form strace(1) itself, env, sudo and time use
# (args_stop_at_first_operand). Its own flags are its own; a flag before it is the script's.
@test "strace-summary: the wrapped command's -n is passed on, not taken for --dry-run" {
  stand_in_strace 0
  summary --json-report="$REPORT" sort -n "$TEST_TMPDIR/table.txt"
  [ "$status" -eq 0 ]
  [ "$(jq -r .status "$REPORT")" = success ]
  [ "$(traced_command)" = "$(printf 'sort\n-n\n%s' "$TEST_TMPDIR/table.txt")" ]
}

@test "strace-summary: -n before the command is a dry run that traces nothing" {
  stand_in_strace 0
  summary -n --json-report="$REPORT" sort "$TEST_TMPDIR/table.txt"
  [ "$status" -eq 0 ]
  [ "$(jq -r .status "$REPORT")" = dry-run ]
  [ "$(argv_count strace)" -eq 0 ]
}

@test "strace-summary: universal flags after the command are the command's own" {
  stand_in_strace 0
  summary --top 3 --json-report="$REPORT" -- ls --dry-run --json-report="$TEST_TMPDIR/x.json"
  [ "$status" -eq 0 ]
  [ "$(jq -r .status "$REPORT")" = success ]
  [ ! -e "$TEST_TMPDIR/x.json" ]
  [ "$(traced_command)" = "$(printf 'ls\n--dry-run\n--json-report=%s' "$TEST_TMPDIR/x.json")" ]
}

@test "strace-summary: the wrapped command's -h is passed on, not taken for --help" {
  stand_in_strace 0
  summary grep -h x "$TEST_TMPDIR/table.txt"
  [ "$status" -eq 0 ]
  [[ "$output" != *"--attach"* ]]
  grep -qx -- -h "$TEST_TMPDIR/strace.args"
}

@test "strace-summary: --dry-run changes nothing in the working directory" {
  stand_in_strace 0
  mkdir work
  local before
  before="$(tree_snapshot "$TEST_TMPDIR/work")"
  cd work
  summary --dry-run --raw "$TEST_TMPDIR/work/raw.txt" -- ls /
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/work")" "$before"
}
