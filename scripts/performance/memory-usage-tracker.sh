#!/usr/bin/env bash
#
# Purpose: poll /proc/<pid>/status and emit a memory-over-time JSON timeseries
# Tags: memory, leak, profile, performance
# Deps-Required: awk
# Deps-Optional:
# OS: linux
# Status: released
#
# Description:
#   Samples /proc/<PID>/status once at the start and then every
#   --interval seconds while the time elapsed stays within --duration:
#   floor(DURATION / INTERVAL) + 1 samples. Writes one JSON line per
#   sample (NDJSON) and a schema-v1 summary. Useful for memory-leak
#   forensics where you want a multi-sample shape (gradual climb?
#   sawtooth? plateau?) that gdb-attach.sh's one-shot backtrace
#   can't show.
#
#   The schedule counts intervals rather than reading a clock, so
#   the few milliseconds each sample takes add to each interval: a
#   long run ends a little after --duration.
#
#   Each sample captures:
#     seq       : sample number, from 1
#     ts_unix   : sample epoch time (whole seconds)
#     vm_rss_kb : resident set size (current resident pages)
#     vm_peak_kb: peak virtual memory size
#     vm_size_kb: total virtual memory
#     vm_data_kb: data segment size (VmData; the stack is VmStk)
#     threads   : Threads: count
#
#   A process with no VmRSS line (a kernel thread or a zombie has
#   none) is refused rather than read as 0.
#
# Exit status: 0 every sample taken; 2 invalid arguments, a status file
# that could not be read or parsed, or the process ended before the last
# sample: the script exists to record the series, not to watch the
# process, so a short series is a run that did part of its job (the
# samples taken are kept, on disk and in the report).
#
# Examples:
#   memory-usage-tracker.sh --pid 1234 --duration 60 --interval 1 \
#       --ndjson /tmp/mem.ndjson --json-report=/tmp/r.json
#   memory-usage-tracker.sh --pid 1234 --duration 5 --interval 0.5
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
. "$LIB_BASH/sampling.sh"

PID=""
DURATION=60
INTERVAL=1
NDJSON_PATH=""
# The file the samples are appended to, renamed over NDJSON_PATH when the run ends.
NDJSON_TMP=""
PROC_ROOT=/proc

usage() {
  cat <<USAGE
$SCRIPT_NAME: poll /proc/<pid>/status and write a memory timeseries.

Usage:
  $SCRIPT_NAME --pid PID [--duration SEC] [--interval SEC] [OPTIONS]

Options:
  --pid PID            PID to track (required).
  --duration SEC       Total tracking time (default: 60). Decimals allowed.
  --interval SEC       Polling interval, more than 0 (default: 1). Decimals allowed.
                       One sample at the start, then one per interval:
                       floor(DURATION / INTERVAL) + 1 samples.
  --ndjson PATH        Write per-sample NDJSON here (one JSON object per line).
  --proc-root DIR      Where proc is mounted (default: /proc), for example a
                       host's /proc mounted inside a container.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Exit status: 0 every sample taken; 2 invalid arguments, a status file that
could not be read, or the process ended during the run (a partial series:
the samples taken are kept).

Notes:
  - Linux only (uses /proc).
  - No root needed: /proc/<pid>/status is readable by every user,
    unless /proc is mounted with hidepid (see proc(5)).
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --duration --interval --ndjson --pid --proc-root

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --pid)
        require_value "$@"
        PID="$2"
        shift 2
        ;;
      --pid=*)
        PID="${1#*=}"
        shift
        ;;
      --duration)
        require_value "$@"
        DURATION="$2"
        shift 2
        ;;
      --duration=*)
        DURATION="${1#*=}"
        shift
        ;;
      --interval)
        require_value "$@"
        INTERVAL="$2"
        shift 2
        ;;
      --interval=*)
        INTERVAL="${1#*=}"
        shift
        ;;
      --ndjson)
        require_value "$@"
        NDJSON_PATH="$2"
        shift 2
        ;;
      --ndjson=*)
        NDJSON_PATH="${1#*=}"
        shift
        ;;
      --proc-root)
        require_value "$@"
        PROC_ROOT="$2"
        shift 2
        ;;
      --proc-root=*)
        PROC_ROOT="${1#*=}"
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

SAMPLES=0
RSS_FIRST=0
RSS_LAST=0
RSS_MIN=0
RSS_MAX=0

# read_status_field TEXT KEY: print KEY's value from a status file's TEXT without spaces
# or the kB unit; print nothing when the file has no such line.
read_status_field() {
  local line value
  while IFS= read -r line; do
    [[ $line == "$2:"* ]] || continue
    value="${line#*:}"
    value="${value//[[:space:]]/}"
    printf '%s' "${value%kB}"
    return 0
  done <<<"$1"
}

# take_sample SEQ: read the status file and record one sample, or stop when the process
# has ended.
take_sample() {
  local seq="$1" statf="$PROC_ROOT/$PID/status" content
  # A process that ended between samples leaves no status file; the test that follows
  # tells that apart from a file that is present but unreadable.
  if ! content="$(cat -- "$statf" 2>/dev/null)"; then
    [[ ! -e "$PROC_ROOT/$PID" ]] || fail "could not read $statf"
    warn "process $PID ended before sample $seq"
    report_add_error "process $PID ended before sample $seq"
    SAMPLING_STOPPED=1
    return 0
  fi
  local rss peak size data threads key
  rss="$(read_status_field "$content" VmRSS)"
  [[ -n $rss ]] || fail "$statf has no VmRSS line (a kernel thread or a zombie has none)"
  peak="$(read_status_field "$content" VmPeak)"
  size="$(read_status_field "$content" VmSize)"
  data="$(read_status_field "$content" VmData)"
  threads="$(read_status_field "$content" Threads)"
  for key in rss peak size data threads; do
    is_integer "${!key}" || fail "$statf: $key is not a number: '${!key}'"
  done
  if [[ -n $NDJSON_PATH ]]; then
    local now
    now="$(now_epoch)"
    printf '{"seq":%s,"ts_unix":%s,"pid":%s,"vm_rss_kb":%s,"vm_peak_kb":%s,"vm_size_kb":%s,"vm_data_kb":%s,"threads":%s}\n' \
      "$seq" "$now" "$PID" "$rss" "$peak" "$size" "$data" "$threads" >>"$NDJSON_TMP" ||
      fail "could not write to $NDJSON_PATH"
  fi
  SAMPLES=$((SAMPLES + 1))
  if ((SAMPLES == 1)); then
    RSS_FIRST="$rss" RSS_MIN="$rss" RSS_MAX="$rss"
  fi
  ((rss >= RSS_MIN)) || RSS_MIN="$rss"
  ((rss <= RSS_MAX)) || RSS_MAX="$rss"
  RSS_LAST="$rss"
}

# open_ndjson: with --ndjson, create its directory and the file the samples are appended to,
# beside it. lib/bash/files.sh refuses a destination that is a directory, a symbolic link or not
# a regular file (a plain redirection would truncate a link's target), and the samples are
# renamed over the destination when the run ends, however it ends: a partial series is kept, and
# a run that ends before its first sample leaves the destination as it was.
open_ndjson() {
  local dir=.
  [[ -n $NDJSON_PATH ]] || return 0
  [[ $NDJSON_PATH != */* ]] || dir="${NDJSON_PATH%/*}/"
  mkdir -p -- "$dir" || fail "could not create the directory of $NDJSON_PATH"
  output_begin_partial NDJSON_TMP "$NDJSON_PATH" || fail "cannot write --ndjson $NDJSON_PATH"
}

validate_args() {
  [[ -n $PID ]] || fail "--pid is required"
  # is_integer, not require_integer: fail also writes the report.
  if ! is_integer "$PID" || ((10#$PID == 0)); then
    fail "--pid must be a positive integer, got: $PID"
  fi
  sampling_validate "$DURATION" "$INTERVAL"
  local os
  os="$(os_kind)"
  [[ $os == linux ]] || fail "Linux only (uses /proc/<pid>/status)"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "performance"
  report_set_param pid "${PID:-}"
  report_set_param duration "$DURATION"
  report_set_param interval "$INTERVAL"
  report_set_param ndjson "${NDJSON_PATH:-}"
  report_set_param proc_root "$PROC_ROOT"
  report_set_param dry_run "$DRY_RUN"
  validate_args

  dry_run_banner
  if would_run; then
    note "DRY-RUN: would sample $PROC_ROOT/$PID/status every ${INTERVAL}s for ${DURATION}s"
    [[ -z $NDJSON_PATH ]] || note "DRY-RUN: would write NDJSON to $NDJSON_PATH"
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    return 0
  fi

  [[ -d "$PROC_ROOT/$PID" ]] || fail "no process with PID $PID under $PROC_ROOT"
  open_ndjson

  sampling_run "$DURATION" "$INTERVAL" take_sample
  if [[ -n $NDJSON_PATH ]]; then
    output_commit_partial "$NDJSON_TMP" "$NDJSON_PATH" || fail "could not write the series to $NDJSON_PATH"
  fi

  report_set_count samples "$SAMPLES"
  report_set_count rss_first_kb "$RSS_FIRST"
  report_set_count rss_last_kb "$RSS_LAST"
  report_set_count rss_min_kb "$RSS_MIN"
  report_set_count rss_max_kb "$RSS_MAX"
  report_set_count rss_growth_kb "$((RSS_LAST - RSS_FIRST))"
  note "summary: $SAMPLES samples; RSS first=${RSS_FIRST}kB last=${RSS_LAST}kB peak=${RSS_MAX}kB growth=$((RSS_LAST - RSS_FIRST))kB"

  local rc=0 status=success
  if ((SAMPLING_STOPPED == 1)); then
    rc=2 status=failure
    record_error "the series is partial: the process ended after $SAMPLES sample(s)"
  fi
  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  return "$rc"
}

main "$@"
