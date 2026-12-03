#!/usr/bin/env bash
#
# Purpose: wrap strace -c -f and summarise its table: top syscalls by time and by count
# Tags: strace, debug, profile
# Deps-Required: strace
# Deps-Optional:
# OS: linux
# Status: released
#
# Description:
#   Runs `strace -c -f` against a command, or attaches to an existing PID for --duration
#   seconds (then stops strace with SIGTERM, on which an attached strace detaches and writes
#   its table), and prints the top syscalls by time and by count, with call and error totals.
#
#   The traced command's own exit status is recorded (counts.command_exit) and warned about,
#   not treated as the summary's failure: a profile of a failing command is still a profile.
#   strace writing no table (attach refused, the command not found), a table that cannot be
#   read, and an attached strace that exits for any reason other than this script's SIGTERM
#   are exit 2.
#
#   Options, the universal ones included, come before the command: every word from the
#   command on is the command's own, so `strace-summary.sh sort -n FILE` traces `sort -n FILE`
#   (-n is sort's, not --dry-run). `--` before the command is optional.
#
#   The raw strace output is kept only with --raw FILE (which must not exist yet: it is never
#   overwritten, and its directory must exist); otherwise it is a temporary file removed at
#   exit. Nothing is written to the log directory but the log.
#
# Examples:
#   strace-summary.sh -- ls /etc
#   strace-summary.sh sort -n data.txt
#   strace-summary.sh --attach 1234 --duration 10
#   strace-summary.sh --raw out.strace -- ./build/server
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

ATTACH_PID=""
DURATION=""
RAW_OUT=""
TOP_N=10
CMD=()

# shellcheck disable=SC2317 # called by args_parse_common for -h and --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: wrap \`strace -c -f\` and summarise its table.

Usage:
  $SCRIPT_NAME [--raw FILE] [--top N] [OPTIONS] [--] CMD [ARGS ...]
  $SCRIPT_NAME --attach PID --duration SECONDS [--raw FILE] [--top N] [OPTIONS]

All options, the universal ones included, go before the command: every word from the
command on is the command's own, so \`$SCRIPT_NAME sort -n FILE\` traces \`sort -n FILE\`.

Options:
  --attach PID        Attach to a running process (needs --duration; no command).
  --duration SECONDS  How long to stay attached (whole or decimal seconds).
  --raw FILE          Keep the raw strace output at FILE, which must not exist and whose
                      directory must (default: not kept; a temporary file removed at exit).
  --top N             How many entries to print per table (default: 10).

Exit status: 0 summarised (whatever the traced command's own status); 2 strace traced
nothing or wrote no readable table, or a bad argument.

Universal options (before the command; after it they are the command's own):
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --attach --duration --raw --top
# The operands are a command line to run, so the flags stop at the first of them, as strace's
# own do (getopt(3), "option processing stops as soon as a nonoption argument is encountered").
args_stop_at_first_operand

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    # --name=value is the same as --name value.
    if [[ $1 == --*=* ]]; then set -- "${1%%=*}" "${1#*=}" "${@:2}"; fi
    case "$1" in
      --attach | --duration | --raw | --top)
        require_value "$@"
        set_value "$1" "$2"
        shift 2
        ;;
      --)
        shift
        CMD=("$@")
        return 0
        ;;
      -*) die "unknown argument: $1 (see --help)" ;;
      *)
        CMD=("$@")
        return 0
        ;;
    esac
  done
}

set_value() {
  case "$1" in
    --attach) ATTACH_PID="$2" ;;
    --duration) DURATION="$2" ;;
    --raw) RAW_OUT="$2" ;;
    --top) TOP_N="$2" ;;
  esac
}

# validate_args: one mode, with what it needs, before any work.
validate_args() {
  require_integer --top "$TOP_N" 1
  # Base 10: TOP_N reaches (( )) later, where a leading zero would read as octal.
  TOP_N=$((10#$TOP_N))
  if [[ -n $ATTACH_PID ]]; then
    ((${#CMD[@]} == 0)) || die "--attach and a command are alternatives: give one"
    require_integer --attach "$ATTACH_PID"
    [[ -d /proc/$ATTACH_PID ]] || die "no process with PID $ATTACH_PID"
    [[ -n $DURATION ]] || die "--duration is required with --attach"
    require_number --duration "$DURATION"
  else
    [[ -z $DURATION ]] || die "--duration applies to --attach only"
    ((${#CMD[@]} > 0)) || die "either --attach PID or a command after -- is required"
  fi
  if [[ -n $RAW_OUT && (-e $RAW_OUT || -L $RAW_OUT) ]]; then
    die "--raw $RAW_OUT already exists; it is not overwritten"
  fi
}

# trace_command RAW: strace the command; its status is the command's (man strace, DIAGNOSTICS).
trace_command() {
  local rc=0
  strace -c -f -e signal=none -o "$1" -- "${CMD[@]}" || rc=$? # the command's status: recorded
  report_set_count command_exit "$rc"
  if ((rc != 0)); then
    warn "the traced command exited $rc"
    report_add_warning "the traced command exited $rc"
  fi
}

# trace_attached RAW: attach for DURATION seconds, then SIGTERM, on which strace detaches.
trace_attached() {
  local strace_pid rc=0
  strace -c -f -e signal=none -o "$1" -p "$ATTACH_PID" &
  strace_pid=$!
  sleep "$DURATION"
  # strace may have ended already (attach refused, target gone): wait reports that below.
  if kill -0 "$strace_pid" 2>/dev/null; then kill -TERM "$strace_pid"; fi
  wait "$strace_pid" || rc=$? # mapped below
  # "the exit status of strace is zero unless no processes has been attached or there was an
  # unexpected error" (man strace, DIAGNOSTICS); 143 is strace ended by this script's SIGTERM.
  if ((rc != 0 && rc != 143)); then
    fail "strace -p $ATTACH_PID exited $rc; see its message above"
  fi
}

# The rows of `strace -c` as "<seconds>\t<usecs>\t<calls>\t<errors>\t<syscall>", between the
# dashed rule under the header and the dashed rule above the total row. The errors column is
# empty for a syscall that never failed.
# shellcheck disable=SC2016 # an awk program, expanded by awk
TABLE_AWK='
  /^[ ]*%[ ]*time[ ]+seconds/ { header = 1; next }
  header && /^[ ]*-+[ ]+-+/ { rules++; next }
  header && rules == 1 && NF >= 5 {
    if (NF >= 6) { errs = $5; sysc = $6 } else { errs = 0; sysc = $5 }
    print $2 "\t" $3 "\t" $4 "\t" errs "\t" sysc
  }
'

# print_top TITLE SORT_KEY: the TOP_N rows by one column.
print_top() {
  note ""
  note "Top $TOP_N syscalls by $1:"
  printf '  %-22s %10s %10s %s\n' "syscall" "seconds" "calls" "errors"
  local sorted sec calls errs sysc shown=0
  sorted="$(printf '%s\n' "${ROWS[@]}" | sort -t $'\t' -k"$2" -rn)"
  while IFS=$'\t' read -r sec _ calls errs sysc && ((shown < TOP_N)); do
    printf '  %-22s %10s %10s %s\n' "$sysc" "$sec" "$calls" "$errs"
    shown=$((shown + 1))
  done <<<"$sorted"
}

# summarise FILE NAME: print and report the table strace wrote to FILE, called NAME in messages.
summarise() {
  local raw="$1" name="$2" row calls errs total_calls=0 total_errors=0
  local table
  table="$(awk "$TABLE_AWK" "$raw")" || fail "could not read $name"
  [[ -n $table ]] || fail "no strace -c summary table in $name"
  mapfile -t ROWS <<<"$table"
  for row in "${ROWS[@]}"; do
    IFS=$'\t' read -r _ _ calls errs _ <<<"$row"
    if ! is_integer "$calls" || ! is_integer "$errs"; then
      fail "unreadable row in $name: $row"
    fi
    total_calls=$((total_calls + calls))
    total_errors=$((total_errors + errs))
  done
  print_top time 1
  print_top count 3
  report_set_count syscalls_observed "${#ROWS[@]}"
  report_set_count total_calls "$total_calls"
  report_set_count total_errors "$total_errors"
  note ""
  note "summary: ${#ROWS[@]} distinct syscalls, $total_calls calls, $total_errors failed calls"
}

# strace_path FILE: FILE as strace -o must be given it. "If the argument begins with '|' or
# '!', the rest of the argument is treated as a command" (man strace, -o): a relative name is
# given as ./FILE, so a file name never reaches strace as a command.
strace_path() {
  if [[ $1 == /* ]]; then printf '%s' "$1"; else printf './%s' "$1"; fi
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"
  validate_args
  require strace

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "development"
  report_set_param attach_pid "${ATTACH_PID:-}"
  report_set_param duration "${DURATION:-}"
  report_set_param top_n "$TOP_N"
  report_set_param raw "$RAW_OUT"
  report_set_param cmd "${CMD[*]+"${CMD[*]}"}"
  dry_run_banner

  if would_run; then
    note "DRY-RUN: would run strace -c -f ${ATTACH_PID:+-p $ATTACH_PID for ${DURATION}s}${CMD[*]+-- ${CMD[*]}}"
    report_finalize dry-run 0
    if [[ -n $JSON_REPORT_PATH ]]; then report_emit "$JSON_REPORT_PATH"; fi
    return 0
  fi

  # strace writes beside --raw, renamed into place once it has finished; without --raw, to a
  # temporary file removed at exit.
  local raw
  if [[ -n $RAW_OUT ]]; then
    output_begin raw "$RAW_OUT" || fail "could not write the raw strace output to $RAW_OUT"
  else
    raw="$(mktemp)" || fail "cannot create a temporary file"
    cleanup_push rm -f -- "$raw"
  fi
  raw="$(strace_path "$raw")"
  note "running strace..."
  if [[ -n $ATTACH_PID ]]; then trace_attached "$raw"; else trace_command "$raw"; fi
  local -a ROWS=()
  [[ -s $raw ]] || fail "strace wrote nothing (it could not trace the target; see its message above)"
  if [[ -n $RAW_OUT ]]; then
    # Kept before it is read, so a table this cannot read is there to look at.
    output_commit "$raw" "$RAW_OUT" || fail "could not move the raw strace output to $RAW_OUT"
    note "raw strace output: $RAW_OUT"
    summarise "$RAW_OUT" "$RAW_OUT"
  else
    summarise "$raw" "strace's output"
  fi
  report_finalize success 0
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
