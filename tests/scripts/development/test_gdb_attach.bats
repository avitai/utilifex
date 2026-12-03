#!/usr/bin/env bats
# shellcheck disable=SC2034
# Tests for scripts/development/gdb-attach.sh.
#
# A real attach needs ptrace permission that CI runners and Yama's ptrace_scope=1 (the default
# on Ubuntu: only a process's ancestors may attach) do not give, so gdb is a stand-in that
# reads the command file given with -x and answers as gdb does: `thread apply all bt` prints a
# "Thread N (...)" header per thread and "#N  ..." frames; `generate-core-file FILE` writes FILE
# ("Saved corefile FILE"); a refused attach prints "Could not attach to process." and,
# under -batch, exits non-zero ("Exit with nonzero status if an error occurs in executing the
# GDB commands in the command files", gdb manual, "Mode Options", -batch). The target PID is
# the test's own shell, which is alive.

load '../../_helpers.bash'

setup() {
  utilifex_test_setup
  SCRIPT="$UTILIFEX_REPO_ROOT/scripts/development/gdb-attach.sh"
  REPORT="$TEST_TMPDIR/r.json"
  export UTILIFEX_LOG_FILE="$TEST_TMPDIR/gdb.log"
  mkdir -p "$TEST_TMPDIR/bin"
}

teardown() { utilifex_test_teardown; }

# A gdb that attaches: two threads of two frames each; writes a core file when asked.
working_gdb() {
  stand_in gdb 'while (($#)); do [[ $1 == -x ]] && script="$2"; shift; done
cp "$script" "$TEST_TMPDIR/gdb.commands"
printf "Thread 2 (Thread 0x7f01 (LWP 11)):\n#0  0x1 in poll ()\n#1  0x2 in main ()\n"
printf "Thread 1 (Thread 0x7f00 (LWP 10)):\n#0  0x3 in read ()\n#1  0x4 in main ()\n"
core=$(sed -n "s/^generate-core-file //p" "$script")
if [[ -n $core ]]; then printf "core" >"$core"; printf "Saved corefile %s\n" "$core"; fi
exit 0'
}

attach() { PATH="$TEST_TMPDIR/bin:$PATH" run "$SCRIPT" "$@" --json-report="$REPORT"; }

# no_log_directory: the log directory cannot be created (XDG_STATE_HOME is a regular file), as
# for a user whose state directory is read-only or full. The outputs must not depend on it.
no_log_directory() {
  unset UTILIFEX_LOG_FILE
  printf 'not a directory\n' >"$TEST_TMPDIR/state-file"
  export XDG_STATE_HOME="$TEST_TMPDIR/state-file"
}

@test "gdb-attach: --help mentions usage" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--pid"* ]]
  [[ "$output" == *"--core"* ]]
}

@test "gdb-attach: missing --pid exits 2" {
  linux_only
  run "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "gdb-attach: a value-taking option given last exits 2 naming it" {
  linux_only
  run "$SCRIPT" --pid
  [ "$status" -eq 2 ]
  [[ "$output" == *"--pid requires a value"* ]]
}

@test "gdb-attach: refuses to attach to PID 1" {
  linux_only
  run "$SCRIPT" --pid 1
  [ "$status" -eq 2 ]
  [[ "$output" == *"PID 1"* ]]
}

@test "gdb-attach: refuses non-numeric PID and timeout" {
  linux_only
  run "$SCRIPT" --pid abc
  [ "$status" -eq 2 ]
  # The message is require_integer's (lib/bash/args.sh): it names the option and the value.
  assert_contains "$output" 'option --pid: "abc" is not a whole number'
  run "$SCRIPT" --pid "$$" --gdb-timeout soon
  [ "$status" -eq 2 ]
}

@test "gdb-attach: refuses non-existent PID" {
  linux_only
  run "$SCRIPT" --pid 999999999
  [ "$status" -eq 2 ]
  [[ "$output" == *"no process"* ]]
}

@test "gdb-attach: a core path with a newline is refused before gdb runs" {
  linux_only
  working_gdb
  attach --pid "$$" --core "$TEST_TMPDIR/x"$'\n'"shell touch $TEST_TMPDIR/injected"
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_TMPDIR/gdb.commands" ]
}

@test "gdb-attach: an existing core file is not overwritten" {
  linux_only
  working_gdb
  printf 'keep me\n' >"$TEST_TMPDIR/old.core"
  attach --pid "$$" --core "$TEST_TMPDIR/old.core"
  [ "$status" -eq 2 ]
  [ "$(cat "$TEST_TMPDIR/old.core")" = "keep me" ]
}

@test "gdb-attach: dry-run is non-destructive" {
  linux_only
  working_gdb
  attach --pid "$$" --dry-run
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/gdb.commands" ]
  [ ! -e "$TEST_TMPDIR/gdb-attach-$$.txt" ]
  [ "$(jq -r .status "$REPORT")" = dry-run ]
}

# The finding: gdb exiting 0 with nothing on its output was reported as success, "0 threads".
@test "gdb-attach: a gdb that prints no backtrace exits 2" {
  linux_only
  stand_in gdb 'exit 0'
  attach --pid "$$"
  [ "$status" -eq 2 ]
  [ "$(jq -r .status "$REPORT")" = failure ]
  [[ "$(jq -r '.errors[0]' "$REPORT")" == *"no thread backtraces"* ]]
}

@test "gdb-attach: threads without a single frame exit 2" {
  linux_only
  # gdb's answer to `bt` for a thread whose stack it cannot read.
  stand_in gdb 'printf "Thread 1 (LWP 10):\nNo stack.\n"; exit 0'
  attach --pid "$$"
  [ "$status" -eq 2 ]
  [[ "$(jq -r '.errors[0]' "$REPORT")" == *"no backtrace frames"* ]]
}

@test "gdb-attach: the backtraces go to --output when the log directory cannot be written" {
  linux_only
  working_gdb
  no_log_directory
  attach --pid "$$" --output "$TEST_TMPDIR/bt.txt"
  [ "$status" -eq 0 ]
  /usr/bin/grep -q '^Thread 2 ' "$TEST_TMPDIR/bt.txt"
  [ "$(jq -r .params.output "$REPORT")" = "$TEST_TMPDIR/bt.txt" ]
}

@test "gdb-attach: without --output the backtraces go to gdb-attach-PID.txt here" {
  linux_only
  working_gdb
  no_log_directory
  attach --pid "$$"
  [ "$status" -eq 0 ]
  /usr/bin/grep -q '^#1  0x4 in main' "$TEST_TMPDIR/gdb-attach-$$.txt"
}

@test "gdb-attach: an existing --output, or default output, is not overwritten" {
  linux_only
  working_gdb
  printf 'earlier capture\n' >"$TEST_TMPDIR/bt.txt"
  attach --pid "$$" --output "$TEST_TMPDIR/bt.txt"
  [ "$status" -eq 2 ]
  [ "$(cat "$TEST_TMPDIR/bt.txt")" = "earlier capture" ]
  printf 'earlier capture\n' >"$TEST_TMPDIR/gdb-attach-$$.txt"
  attach --pid "$$"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--output"* ]]
  [ "$(cat "$TEST_TMPDIR/gdb-attach-$$.txt")" = "earlier capture" ]
  [ ! -e "$TEST_TMPDIR/gdb.commands" ]
}

@test "gdb-attach: an --output or --core in a missing directory is refused before gdb runs" {
  linux_only
  working_gdb
  attach --pid "$$" --output "$TEST_TMPDIR/missing/bt.txt"
  [ "$status" -eq 2 ]
  [[ "$output" == *"missing"* ]]
  attach --pid "$$" --core "$TEST_TMPDIR/missing/x.core"
  [ "$status" -eq 2 ]
  [[ "$output" == *"missing"* ]]
  [ ! -e "$TEST_TMPDIR/gdb.commands" ]
}

@test "gdb-attach: a refused attach keeps gdb's own message in the output file" {
  linux_only
  stand_in gdb 'printf "ptrace: Operation not permitted.\n"; exit 1'
  attach --pid "$$" --output "$TEST_TMPDIR/bt.txt"
  [ "$status" -eq 2 ]
  /usr/bin/grep -q 'Operation not permitted' "$TEST_TMPDIR/bt.txt"
}

@test "gdb-attach: a core from a gdb that timed out is not left at --core" {
  linux_only
  working_gdb
  # Runs gdb to the end (it writes the core), then answers as timeout(1) does when it had to
  # stop the command: 124. Its first three words are --signal=INT --kill-after=5 SECONDS.
  stand_in timeout 'shift 3
"$@"
exit 124'
  attach --pid "$$" --core "$TEST_TMPDIR/late.core"
  [ "$status" -eq 2 ]
  [ ! -e "$TEST_TMPDIR/late.core" ]
}

# A value that starts with "-" is the option's value, never a flag (docs/style.md, "Universal
# CLI flags").
@test "gdb-attach: --output and --core take a value that starts with a dash" {
  linux_only
  working_gdb
  attach --pid "$$" --output -h --core -n
  [ "$status" -eq 0 ]
  [[ "$output" != *"Usage:"* ]]
  /usr/bin/grep -q '^Thread 1 ' "$TEST_TMPDIR/-h"
  [ "$(cat "$TEST_TMPDIR/-n")" = core ]
  [ "$(jq -r .status "$REPORT")" = success ]
}

@test "gdb-attach: --pid and --gdb-timeout given a dash value are refused, not read as flags" {
  linux_only
  working_gdb
  attach --pid -h
  [ "$status" -eq 2 ]
  assert_contains "$output" 'option --pid: "-h" is not a whole number'
  attach --pid "$$" --gdb-timeout --version
  [ "$status" -eq 2 ]
  assert_contains "$output" 'option --gdb-timeout: "--version" is not a whole number'
  [ ! -e "$TEST_TMPDIR/gdb.commands" ]
}

@test "gdb-attach: a successful attach counts threads and frames and detaches" {
  linux_only
  working_gdb
  attach --pid "$$"
  [ "$status" -eq 0 ]
  [ "$(jq -r .counts.threads "$REPORT")" = 2 ]
  [ "$(jq -r .counts.backtrace_frames "$REPORT")" = 4 ]
  grep -qx 'detach' "$TEST_TMPDIR/gdb.commands"
}

@test "gdb-attach: --core writes the core file and reports its size" {
  linux_only
  working_gdb
  attach --pid "$$" --core "$TEST_TMPDIR/new dir.core"
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/new dir.core" ]
  [ "$(jq -r .counts.core_bytes "$REPORT")" = 4 ]
}

@test "gdb-attach: a core file gdb did not write exits 2" {
  linux_only
  stand_in gdb 'printf "Thread 1 (LWP 10):\n#0  0x1 in main ()\n"; exit 0'
  attach --pid "$$" --core "$TEST_TMPDIR/never.core"
  [ "$status" -eq 2 ]
  [[ "$(jq -r '.errors[0]' "$REPORT")" == *"never.core"* ]]
}

@test "gdb-attach: a refused attach exits 2 and names ptrace" {
  linux_only
  # What gdb 15.1 (Ubuntu 24.04) printed, attaching to a sibling process under ptrace_scope=1.
  stand_in gdb 'printf "Could not attach to process.  If your uid matches the uid of the target\n"
printf "process, check the setting of /proc/sys/kernel/yama/ptrace_scope, or try\n"
printf "ptrace: Inappropriate ioctl for device.\n"; exit 1'
  attach --pid "$$"
  [ "$status" -eq 2 ]
  [[ "$(jq -r '.errors | join(" ")' "$REPORT")" == *"ptrace"* ]]
}

# GNU timeout: "If the command times out, and --preserve-status is not set, then exit with
# status 124" (timeout --help).
@test "gdb-attach: a gdb stopped by the timeout exits 2, not 124" {
  linux_only
  working_gdb
  stand_in timeout 'exit 124'
  attach --pid "$$" --gdb-timeout 7
  [ "$status" -eq 2 ]
  [[ "$(jq -r '.errors[0]' "$REPORT")" == *"timed out after 7s"* ]]
}

@test "gdb-attach: --dry-run changes nothing in the working directory" {
  linux_only
  working_gdb
  mkdir work
  local before
  before="$(tree_snapshot "$TEST_TMPDIR/work")"
  cd work
  attach --pid "$$" --dry-run --output "$TEST_TMPDIR/work/out.txt" --core "$TEST_TMPDIR/work/core"
  [ "$status" -eq 0 ]
  assert_equal "$(tree_snapshot "$TEST_TMPDIR/work")" "$before"
}
