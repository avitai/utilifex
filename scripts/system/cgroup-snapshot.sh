#!/usr/bin/env bash
#
# Purpose: poll cgroup v2 metrics for one cgroup and emit an NDJSON timeseries
# Tags: cgroup, cgroups-v2, psi, memory, cpu, system
# Deps-Required: awk
# Deps-Optional:
# OS: linux
# Status: released
#
# Description:
#   Reads the cgroup v2 metrics for one path under /sys/fs/cgroup/
#   once at the start and then every --interval seconds while the
#   time elapsed stays within --duration: floor(DURATION / INTERVAL)
#   + 1 samples. Emits one JSON object per sample (NDJSON) plus a
#   schema-v1 summary. The schedule counts intervals rather than
#   reading a clock, so the time each sample takes adds to each
#   interval.
#
#   Per-sample fields:
#     seq                : sample number, from 1
#     ts_unix            : sample epoch (whole seconds)
#     cgroup             : relative path under /sys/fs/cgroup
#     cpu_usage_usec     : cumulative CPU usage (cpu.stat:usage_usec)
#     cpu_user_usec
#     cpu_system_usec
#     mem_current_bytes  : memory.current
#     cpu_psi_avg10      : cpu.pressure 'some' avg10 (% stalled)
#     mem_psi_avg10
#     io_psi_avg10
#
#   cpu.stat exists in every cgroup, so a missing or unreadable one
#   is an error. memory.current exists only in a non-root cgroup
#   whose parent enables the memory controller, and the pressure
#   files only on a kernel with PSI: where one is absent, its field
#   is null and the report says so once. A file that is present but
#   cannot be read or parsed is an error.
#
#   Refuses to run on cgroup v1 hosts (the file layout is
#   incompatible).
#
# Exit status: 0 every sample taken; 2 invalid arguments, a metric
# file that could not be read or parsed, or the cgroup was removed
# before the last sample: the script exists to record the series, not
# to watch the cgroup, so a short series is a run that did part of its
# job (the samples taken are kept, on disk and in the report).
#
# Examples:
#   cgroup-snapshot.sh --cgroup user.slice --duration 30 --interval 1 \
#       --ndjson /tmp/cg.ndjson --json-report=/tmp/cg.json
#   cgroup-snapshot.sh --cgroup system.slice/myapp.service --duration 300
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

CGROUP_PATH=""
DURATION=30
INTERVAL=1
NDJSON_PATH=""
# The file the samples are appended to, renamed over NDJSON_PATH when the run ends.
NDJSON_TMP=""
CGROUP_ROOT="/sys/fs/cgroup"
TARGET=""

usage() {
  cat <<USAGE
$SCRIPT_NAME: poll cgroup v2 metrics and write a timeseries.

Usage:
  $SCRIPT_NAME --cgroup PATH [--duration SEC] [--interval SEC]
               [--ndjson PATH] [--cgroup-root DIR] [OPTIONS]

Options:
  --cgroup PATH       Relative path under \$CGROUP_ROOT (e.g.
                      'user.slice', 'system.slice/myapp.service'). Pass
                      '/' for the root cgroup. No '..' components.
  --duration SEC      Total polling time (default: 30). Decimals allowed.
  --interval SEC      Polling interval, more than 0 (default: 1). Decimals
                      allowed. One sample at the start, then one per
                      interval: floor(DURATION / INTERVAL) + 1 samples.
  --ndjson PATH       Write per-sample NDJSON here.
  --cgroup-root DIR   Mount point of the unified hierarchy
                      (default: /sys/fs/cgroup).

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Exit status: 0 every sample taken; 2 invalid arguments, a metric file that
could not be read, or the cgroup was removed during the run (a partial
series: the samples taken are kept).
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --cgroup --cgroup-root --duration --interval --ndjson

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cgroup)
        require_value "$@"
        CGROUP_PATH="$2"
        shift 2
        ;;
      --cgroup=*)
        CGROUP_PATH="${1#*=}"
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
      --cgroup-root)
        require_value "$@"
        CGROUP_ROOT="$2"
        shift 2
        ;;
      --cgroup-root=*)
        CGROUP_ROOT="${1#*=}"
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

SAMPLES=0
MEM_FIRST=""
MEM_LAST=""
MEM_MAX=""
MEM_ABSENT=0
CPU_FIRST=0
CPU_LAST=0
WARNED=" "

# warn_once FILE: report, once per run, that FILE is absent from the cgroup.
warn_once() {
  [[ $WARNED != *" $1 "* ]] || return 0
  WARNED+="$1 "
  warn "$1 is not present in $TARGET; its field is null"
  report_add_warning "$1 is not present in $TARGET; its field is null"
}

# read_metric FILE: print FILE's content, or exit 2 when it cannot be read.
read_metric() {
  local content
  content="$(cat -- "$TARGET/$1")" || fail "could not read $TARGET/$1"
  printf '%s' "$content"
}

# read_cpu_stat: set CPU_USAGE, CPU_USER and CPU_SYSTEM from cpu.stat.
read_cpu_stat() {
  local content key value
  [[ -e "$TARGET/cpu.stat" ]] || fail "$TARGET/cpu.stat is missing; every cgroup v2 cgroup has one"
  content="$(read_metric cpu.stat)"
  CPU_USAGE="" CPU_USER="" CPU_SYSTEM=""
  while read -r key value; do
    case "$key" in
      usage_usec) CPU_USAGE="$value" ;;
      user_usec) CPU_USER="$value" ;;
      system_usec) CPU_SYSTEM="$value" ;;
    esac
  done <<<"$content"
  for key in CPU_USAGE CPU_USER CPU_SYSTEM; do
    is_integer "${!key}" || fail "$TARGET/cpu.stat: no number for ${key,,}: '${!key}'"
  done
}

# read_memory: set MEMORY to memory.current in bytes, or to null where the file is absent.
read_memory() {
  if [[ ! -e "$TARGET/memory.current" ]]; then
    warn_once memory.current
    MEMORY=null
    MEM_ABSENT=1
    return 0
  fi
  MEMORY="$(read_metric memory.current)"
  is_integer "$MEMORY" || fail "$TARGET/memory.current is not a number: '$MEMORY'"
}

# read_psi KIND: set PSI to the 'some' avg10 of KIND.pressure, or to null where it is absent.
# A line reads: "some avg10=0.42 avg60=0.31 avg300=0.10 total=12345" (psi.rst).
read_psi() {
  local file="$1.pressure" content kind word
  PSI=""
  if [[ ! -e "$TARGET/$file" ]]; then
    warn_once "$file"
    PSI=null
    return 0
  fi
  content="$(read_metric "$file")"
  while read -r kind rest; do
    [[ $kind == some ]] || continue
    for word in $rest; do
      [[ $word != avg10=* ]] || PSI="${word#avg10=}"
    done
  done <<<"$content"
  [[ $PSI =~ ^[0-9]+([.][0-9]+)?$ ]] || fail "$TARGET/$file has no 'some avg10=' number"
}

# take_sample SEQ: read every metric and record one sample, or stop when the cgroup is gone.
take_sample() {
  local seq="$1" now cpu_psi mem_psi io_psi
  if [[ ! -d $TARGET ]]; then
    warn "cgroup $CGROUP_PATH was removed before sample $seq"
    report_add_error "cgroup $CGROUP_PATH was removed before sample $seq"
    SAMPLING_STOPPED=1
    return 0
  fi
  now="$(now_epoch)"
  read_cpu_stat
  read_memory
  read_psi cpu
  cpu_psi="$PSI"
  read_psi memory
  mem_psi="$PSI"
  read_psi io
  io_psi="$PSI"
  local name
  name="$(json_escape "$CGROUP_PATH")"
  if [[ -n $NDJSON_PATH ]]; then
    printf '{"seq":%s,"ts_unix":%s,"cgroup":"%s","cpu_usage_usec":%s,"cpu_user_usec":%s,"cpu_system_usec":%s,"mem_current_bytes":%s,"cpu_psi_avg10":%s,"mem_psi_avg10":%s,"io_psi_avg10":%s}\n' \
      "$seq" "$now" "$name" "$CPU_USAGE" "$CPU_USER" "$CPU_SYSTEM" "$MEMORY" "$cpu_psi" "$mem_psi" "$io_psi" >>"$NDJSON_TMP" ||
      fail "could not write to $NDJSON_PATH"
  fi
  SAMPLES=$((SAMPLES + 1))
  ((SAMPLES > 1)) || CPU_FIRST="$CPU_USAGE"
  CPU_LAST="$CPU_USAGE"
  if [[ $MEMORY != null ]]; then
    [[ -n $MEM_FIRST ]] || MEM_FIRST="$MEMORY" MEM_MAX="$MEMORY"
    ((MEMORY <= MEM_MAX)) || MEM_MAX="$MEMORY"
    MEM_LAST="$MEMORY"
  fi
}

# validate_args: exit 2 on a bad option value; set TARGET to the cgroup's directory.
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
  [[ -n $CGROUP_PATH ]] || fail "--cgroup is required"
  [[ "/$CGROUP_PATH/" != */../* ]] || fail "--cgroup may not hold a '..' component: $CGROUP_PATH"
  sampling_validate "$DURATION" "$INTERVAL"
  local os
  os="$(os_kind)"
  [[ $os == linux ]] || fail "Linux only (uses /sys/fs/cgroup)"
  # Refuse on cgroup v1 (the unified hierarchy has cgroup.controllers).
  [[ -f "$CGROUP_ROOT/cgroup.controllers" ]] ||
    fail "cgroup v2 not detected at $CGROUP_ROOT (no cgroup.controllers); v1 hosts are not supported"
  if [[ $CGROUP_PATH == "/" ]]; then
    TARGET="$CGROUP_ROOT"
  else
    TARGET="$CGROUP_ROOT/${CGROUP_PATH#/}"
  fi
  [[ -d $TARGET ]] || fail "cgroup not found: $TARGET"
}

# report_summary: the run's counts; the memory ones only when every sample had memory.current.
report_summary() {
  report_set_count samples "$SAMPLES"
  local summary="summary: $SAMPLES samples; cpu delta=$((CPU_LAST - CPU_FIRST))us"
  if ((MEM_ABSENT == 0 && SAMPLES > 0)); then
    report_set_count mem_first_bytes "$MEM_FIRST"
    report_set_count mem_last_bytes "$MEM_LAST"
    report_set_count mem_max_bytes "$MEM_MAX"
    report_set_count mem_growth_bytes "$((MEM_LAST - MEM_FIRST))"
    summary+="; mem peak=${MEM_MAX} bytes; mem growth=$((MEM_LAST - MEM_FIRST)) bytes"
  fi
  report_set_count cpu_delta_usec "$((CPU_LAST - CPU_FIRST))"
  note "$summary"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "system"
  report_set_param cgroup "${CGROUP_PATH:-}"
  report_set_param cgroup_root "$CGROUP_ROOT"
  report_set_param duration "$DURATION"
  report_set_param interval "$INTERVAL"
  report_set_param ndjson "${NDJSON_PATH:-}"
  report_set_param dry_run "$DRY_RUN"
  validate_args

  dry_run_banner
  if would_run; then
    note "DRY-RUN: would poll $TARGET every ${INTERVAL}s for ${DURATION}s"
    [[ -z $NDJSON_PATH ]] || note "DRY-RUN: would write NDJSON to $NDJSON_PATH"
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    return 0
  fi

  open_ndjson

  sampling_run "$DURATION" "$INTERVAL" take_sample
  if [[ -n $NDJSON_PATH ]]; then
    output_commit_partial "$NDJSON_TMP" "$NDJSON_PATH" || fail "could not write the series to $NDJSON_PATH"
  fi
  report_summary

  local rc=0 status=success
  if ((SAMPLING_STOPPED == 1)); then
    rc=2 status=failure
    record_error "the series is partial: the cgroup was removed after $SAMPLES sample(s)"
  fi
  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  return "$rc"
}

main "$@"
