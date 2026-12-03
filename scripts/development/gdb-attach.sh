#!/usr/bin/env bash
#
# Purpose: safely attach gdb to a running PID for backtrace forensics
# Tags: gdb, debug, forensics
# Deps-Required: gdb timeout
# Deps-Optional:
# OS: linux
# Status: released
#
# Description:
#   Attach gdb to a running PID, dump backtraces of every thread,
#   optionally generate a core file, and detach. The "what is this
#   stuck process actually doing?" forensic. Reads /proc, so Linux only.
#
#   gdb's output (the backtraces) goes to --output FILE, by default gdb-attach-PID.txt in the
#   current directory; it is kept when gdb fails, since it holds gdb's own message. Nothing is
#   written to the log directory but the log.
#
#   Safety rails:
#     - Refuses PID 1, a PID that is not a number, and a PID with no process.
#     - Refuses an --output or --core path that already exists (neither is ever overwritten),
#       is in a missing directory, or (--core) holds a newline (gdb reads its commands line by
#       line). The core is written beside --core and renamed into place only when gdb finished,
#       so a core from a gdb that failed or timed out is never left at --core.
#     - Attaching to another user's process needs CAP_SYS_PTRACE, and a Yama
#       ptrace_scope of 1 (Ubuntu's default) also refuses attaching to a process
#       that is not gdb's child: gdb then exits non-zero and so does this script.
#     - Stops gdb after --gdb-timeout seconds (default 30) with SIGINT, then SIGKILL 5 s later.
#     - Always detaches via gdb's `detach` and `quit`.
#
#   Exit status: 0 backtraces taken (and the core written, with --core); 2 gdb could not
#   attach or finish (a refused ptrace, a timeout, output with no thread or no frame, a core it
#   did not write) or an argument is wrong.
#
# Examples:
#   gdb-attach.sh --pid 1234
#   gdb-attach.sh --pid 1234 --output /tmp/stuck.txt --core /tmp/stuck.core
#   gdb-attach.sh --pid 1234 --gdb-timeout 60 --json-report=/tmp/gdb.json
#
set -Eeuo pipefail

# The script's own directory and name by parameter expansion: no command runs before the
# library loads, so a system without coreutils on PATH meets the library's own message.
SCRIPT_DIR=.
[[ ${BASH_SOURCE[0]} != */* ]] || SCRIPT_DIR="${BASH_SOURCE[0]%/*}/"
[[ $SCRIPT_DIR == /* ]] || SCRIPT_DIR="./$SCRIPT_DIR"
SCRIPT_DIR="$(cd -- "$SCRIPT_DIR" && pwd)"
SCRIPT_NAME="${0##*/}"
SCRIPT_NAME="${SCRIPT_NAME%.sh}"

LIB_BASH="${UTILIFEX_LIB_BASH:-}"
if [[ -z $LIB_BASH ]]; then
  d="$SCRIPT_DIR"
  while [[ -n $d && $d != "/" ]]; do
    if [[ -d "$d/lib/bash" ]]; then
      LIB_BASH="$d/lib/bash"
      break
    fi
    d="${d%/*}"
  done
fi
[[ -d $LIB_BASH ]] || {
  printf '[ERROR] cannot locate lib/bash/; set UTILIFEX_LIB_BASH\n' >&2
  exit 2
}

# shellcheck source=/dev/null
. "$LIB_BASH/portable.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/log.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/traps.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/dryrun.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/json.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/args.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/files.sh"

PID=""
CORE=""
OUTPUT=""
GDB_TIMEOUT=30
# timeout(1) or gtimeout (timeout_command, portable.sh).
TIMEOUT_CMD=""

# shellcheck disable=SC2317 # called by args_parse_common for -h and --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: attach gdb to a running process for backtrace forensics.

Usage:
  $SCRIPT_NAME --pid PID [--output FILE] [--core PATH] [--gdb-timeout SECONDS] [OPTIONS]

Options:
  --pid PID                  Process ID to attach to (required).
  --output FILE              Write gdb's output (the backtraces) to FILE, which must not
                             exist yet (default: gdb-attach-PID.txt in the current
                             directory). Kept when gdb fails: it holds gdb's message.
  --core PATH                Generate a core file at PATH (must not exist yet).
  --gdb-timeout SECONDS      Stop gdb if it takes longer (default: 30); exit 2.

Exit status: 0 backtraces taken; 2 gdb could not attach or finish, printed no thread or no
backtrace frame, or a bad argument.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --core --gdb-timeout --output --pid

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    # --name=value is the same as --name value.
    if [[ $1 == --*=* ]]; then set -- "${1%%=*}" "${1#*=}" "${@:2}"; fi
    case "$1" in
      --pid)
        require_value "$@"
        PID="$2"
        shift 2
        ;;
      --core)
        require_value "$@"
        CORE="$2"
        shift 2
        ;;
      --output)
        require_value "$@"
        OUTPUT="$2"
        shift 2
        ;;
      --gdb-timeout)
        require_value "$@"
        GDB_TIMEOUT="$2"
        shift 2
        ;;
      *) die "unknown argument: $1 (see --help)" ;;
    esac
  done
}

# validate_args: everything that needs no report and no gdb.
validate_args() {
  [[ -n $PID ]] || die "--pid is required"
  require_integer --pid "$PID"
  ((10#$PID > 1)) || die "refusing to attach to PID 1 (init) or 0"
  [[ -d /proc/$PID ]] || die "no process with PID $PID"
  require_integer --gdb-timeout "$GDB_TIMEOUT" 1
  if [[ -n $CORE ]]; then
    [[ $CORE != *$'\n'* && $CORE != *$'\r'* ]] || die "--core must not contain a line break"
    [[ ! -e $CORE && ! -L $CORE ]] || die "--core $CORE already exists; it is not overwritten"
  fi
  [[ -n $OUTPUT ]] || OUTPUT="gdb-attach-$((10#$PID)).txt"
  if [[ -e $OUTPUT || -L $OUTPUT ]]; then
    die "--output $OUTPUT already exists; it is not overwritten (give another --output)"
  fi
}

# describe_target: the executable, when /proc allows reading it.
describe_target() {
  local exe
  if exe="$(readlink "/proc/$PID/exe")"; then
    note "target: PID=$PID exe=$exe"
  else
    warn "cannot read /proc/$PID/exe (another user's process? ptrace restrictions?)"
    report_add_warning "/proc/$PID/exe unreadable"
  fi
}

# build_gdb_script [CORE_FILE]: the commands for `gdb -batch -p PID -x FILE`; with CORE_FILE,
# generate a core file there.
build_gdb_script() {
  cat <<'GDBSCRIPT'
set pagination off
set print thread-events off
info proc all
info threads
thread apply all bt full
info registers
GDBSCRIPT
  if [[ -n ${1:-} ]]; then
    # A relative name starting with "-" is given as ./NAME, never as what looks like an option.
    if [[ $1 == -* ]]; then
      printf 'generate-core-file ./%s\n' "$1"
    else
      printf 'generate-core-file %s\n' "$1"
    fi
  fi
  printf 'detach\nquit\n'
}

# count_matches VAR REGEX FILE: VAR=the number of lines of FILE matching REGEX. grep -c exits
# 1 when no line matched, which is a count of 0; any other failure ends the run.
count_matches() {
  local n rc=0
  n="$(grep -c -E -- "$2" "$3")" || rc=$?
  ((rc <= 1)) || fail "could not read gdb's output $3 (grep exit $rc)"
  printf -v "$1" '%s' "$n"
}

# commit_core TMP: the core gdb wrote to TMP, beside --core, renamed into place; gdb writing
# nothing there (the file output_begin created stays empty) is a core it did not write.
commit_core() {
  [[ -n $CORE ]] || return 0
  local size
  [[ -s $1 ]] || fail "gdb did not write the core file $CORE"
  output_commit "$1" "$CORE" || fail "could not move the core file into place at $CORE"
  size="$(file_size "$CORE")" || fail "could not read the size of the core file $CORE"
  note "core file: $CORE ($size bytes)"
  report_set_param core_written "$CORE"
  report_set_count core_bytes "$size"
}

# run_gdb COMMANDS TMP: run gdb with COMMANDS, its output to TMP, which becomes --output
# whatever gdb did (gdb's own message is what a failed attach leaves); then judge the run.
run_gdb() {
  local rc=0
  note "attaching gdb to PID $PID (timeout ${GDB_TIMEOUT}s)..."
  "$TIMEOUT_CMD" --signal=INT --kill-after=5 "$GDB_TIMEOUT" \
    gdb -batch -nx -p "$PID" -x "$1" >"$2" 2>&1 || rc=$? # mapped below
  report_set_count gdb_exit "$rc"
  output_commit "$2" "$OUTPUT" || fail "could not move gdb's output into place at $OUTPUT"
  note "wrote gdb output: $OUTPUT"

  local threads frames
  count_matches threads '^Thread ' "$OUTPUT"
  count_matches frames '^#[0-9]' "$OUTPUT"
  report_set_count threads "$threads"
  report_set_count backtrace_frames "$frames"
  note "threads observed: $threads, backtrace frames: $frames"

  # GNU timeout: 124 when it stopped gdb, 137 when it had to KILL it (timeout --help).
  if ((rc == 124 || rc == 137)); then
    fail "gdb timed out after ${GDB_TIMEOUT}s (exit $rc); partial output in $OUTPUT"
  fi
  if ((rc != 0)); then
    local hint=""
    if grep -q -E 'Could not attach to process|ptrace: Operation not permitted' "$OUTPUT"; then
      hint="; ptrace was refused (another user's process, or Yama ptrace_scope in /proc/sys/kernel/yama/ptrace_scope)"
    fi
    fail "gdb exited $rc$hint; see $OUTPUT"
  fi
  # `thread apply all bt` prints a "Thread N" header for every thread, the only one included,
  # and a "#N" line per frame: without them gdb took no backtrace, whatever its status.
  ((threads > 0)) || fail "gdb printed no thread backtraces (exit 0); see $OUTPUT"
  ((frames > 0)) || fail "gdb printed no backtrace frames for $threads thread(s); see $OUTPUT"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"
  validate_args
  require gdb
  # timeout(1), or gtimeout where Homebrew's coreutils installed it (portable.sh).
  # shellcheck disable=SC2310 # timeout_command's status is read: 1 is neither tool installed
  TIMEOUT_CMD="$(timeout_command)" || require timeout "or gtimeout, from GNU coreutils"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "development"
  report_set_param pid "$PID"
  report_set_param core "${CORE:-}"
  report_set_param output "$OUTPUT"
  report_set_param gdb_timeout "$GDB_TIMEOUT"
  dry_run_banner
  describe_target

  if would_run; then
    note "DRY-RUN: would run: timeout $GDB_TIMEOUT gdb -batch -nx -p $PID -x COMMANDS," \
      "writing its output to $OUTPUT${CORE:+ and a core file to $CORE}"
    report_finalize dry-run 0
    if [[ -n $JSON_REPORT_PATH ]]; then report_emit "$JSON_REPORT_PATH"; fi
    return 0
  fi

  local script_file out_tmp core_tmp=""
  output_begin out_tmp "$OUTPUT" || fail "could not write gdb's output to $OUTPUT"
  if [[ -n $CORE ]]; then
    output_begin core_tmp "$CORE" || fail "could not write the core file $CORE"
  fi
  script_file="$(mktemp)" || fail "cannot create a temporary file"
  cleanup_push rm -f -- "$script_file"
  build_gdb_script "$core_tmp" >"$script_file"

  run_gdb "$script_file" "$out_tmp"
  commit_core "$core_tmp"

  report_finalize success 0
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
