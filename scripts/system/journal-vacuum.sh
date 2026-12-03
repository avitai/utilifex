#!/usr/bin/env bash
#
# Purpose: vacuum archived systemd journal files and report the bytes freed
# Tags: systemd, journalctl, disk, cleanup, system
# Deps-Required: journalctl df awk
# Deps-Optional:
# OS: linux
# Status: released
#
# Description:
#   Wraps `journalctl --vacuum-time` and/or `--vacuum-size` with
#   safety rails:
#
#     - Captures `journalctl --disk-usage` before and after; reports
#       bytes freed in the JSON report.
#     - Does not vacuum when the partition holding the journal has less
#       than --refuse-below-free-mb MB free (default 200): a partition
#       that full is a fault to look into first, and the journal may
#       record what filled it. The option is a guard that stops the run;
#       it never deletes to reach that much free space.
#       --refuse-below-free-mb 0 turns the check off.
#     - Dry-run by default: pass --apply to actually remove logs.
#     - journalctl(1): "the vacuuming operation only operates on
#       archived journal files"; the active journal is never removed.
#     - Refuses a limit of 0, which journalctl reads as "no limit".
#
#   Both limits go to one journalctl call, as journalctl(1) allows.
#
#   journalctl exits 0 even when it could not delete a file (systemd 255,
#   without write permission on the journal directory: "Failed to delete
#   archived journal PATH: Permission denied", then "freed 0B"), so each
#   "Failed to" line it prints is read: any one makes the run exit 2.
#
# Exit status: 0 vacuumed (or dry run); 2 invalid arguments, less free
# space than --refuse-below-free-mb, journalctl could not delete a file it meant to (run as
# root), or journalctl or df failed or printed something that could not
# be read.
#
# Examples:
#   journal-vacuum.sh --keep-time 30d
#   journal-vacuum.sh --keep-size 500M --apply
#   journal-vacuum.sh --keep-time 7d --keep-size 200M --apply \
#       --json-report=/var/log/journal-vacuum.json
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

KEEP_TIME=""
KEEP_SIZE=""
KEEP_TIME_SET=0
KEEP_SIZE_SET=0
APPLY=0
REFUSE_BELOW_FREE_MB=200
JOURNAL_DIR=""
# journalctl options naming the journal store; empty means its default paths.
JOURNALCTL_DIR_ARGS=()

usage() {
  cat <<USAGE
$SCRIPT_NAME: vacuum archived systemd journal files.

Usage:
  $SCRIPT_NAME [--keep-time DURATION] [--keep-size SIZE]
               [--apply] [--refuse-below-free-mb MB] [OPTIONS]

Options:
  --keep-time DURATION    Pass to 'journalctl --vacuum-time' (e.g. 30d).
  --keep-size SIZE        Pass to 'journalctl --vacuum-size' (e.g. 500M).
  --apply                 Actually run the vacuum (default: dry-run).
  --refuse-below-free-mb MB
                          Do not vacuum when the journal's partition has less
                          than MB free (default: 200; 0 turns the check off):
                          a partition that full is looked into first, as the
                          journal may record what filled it. A guard that stops
                          the run, never a target the vacuum deletes to reach.
  --journal-dir DIR       Measure and vacuum the journal store DIR
                          ('journalctl --directory'); its partition is the one
                          checked for free space. Without it, journalctl uses
                          its default runtime and system journal paths and the
                          free-space check uses /var/log/journal, or
                          /run/log/journal where that is the only one.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Exit status: 0 vacuumed or dry run; 2 invalid arguments, less free space
than --refuse-below-free-mb, journalctl could not delete a file it meant to (it prints "Failed to
delete ... Permission denied" and still exits 0: run as root), or
journalctl or df failed.

Notes:
  - Pass at least one of --keep-time / --keep-size, neither of them 0:
    journalctl reads a limit of 0 as no limit.
  - Only archived journals are removed; the active journal is preserved.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --journal-dir --keep-size --keep-time --refuse-below-free-mb

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --keep-time)
        require_value "$@"
        KEEP_TIME="$2" KEEP_TIME_SET=1
        shift 2
        ;;
      --keep-time=*)
        KEEP_TIME="${1#*=}" KEEP_TIME_SET=1
        shift
        ;;
      --keep-size)
        require_value "$@"
        KEEP_SIZE="$2" KEEP_SIZE_SET=1
        shift 2
        ;;
      --keep-size=*)
        KEEP_SIZE="${1#*=}" KEEP_SIZE_SET=1
        shift
        ;;
      --apply)
        APPLY=1
        shift
        ;;
      --refuse-below-free-mb)
        require_value "$@"
        REFUSE_BELOW_FREE_MB="$2"
        shift 2
        ;;
      --refuse-below-free-mb=*)
        REFUSE_BELOW_FREE_MB="${1#*=}"
        shift
        ;;
      --journal-dir)
        require_value "$@"
        JOURNAL_DIR="$2"
        shift 2
        ;;
      --journal-dir=*)
        JOURNAL_DIR="${1#*=}"
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

# check_limit NAME VAR: trim the spaces around the limit in the variable named VAR, then exit
# 2 for an empty limit or one journalctl reads as "no limit". journalctl (systemd 255) skips
# spaces around and inside a size or a time ("--vacuum-size= 0", "--vacuum-size=0 M" and
# "--vacuum-time=0d 0h" each vacuum nothing), so a limit with no digit other than 0 is 0
# however it is written.
check_limit() {
  local -n _cl_value="$2"
  _cl_value="${_cl_value#"${_cl_value%%[![:space:]]*}"}"
  _cl_value="${_cl_value%"${_cl_value##*[![:space:]]}"}"
  [[ -n $_cl_value ]] || fail "$1 needs a non-empty value"
  [[ $_cl_value =~ [1-9] ]] ||
    fail "$1 '$_cl_value' is a limit of 0, which journalctl reads as no limit at all"
}

validate_args() {
  ((KEEP_TIME_SET + KEEP_SIZE_SET > 0)) || fail "must specify at least one of --keep-time / --keep-size"
  ((KEEP_TIME_SET == 0)) || check_limit --keep-time KEEP_TIME
  ((KEEP_SIZE_SET == 0)) || check_limit --keep-size KEEP_SIZE
  # is_integer, not require_integer: fail also writes the report.
  is_integer "$REFUSE_BELOW_FREE_MB" || fail "--refuse-below-free-mb must be a whole number of MB, got: $REFUSE_BELOW_FREE_MB"
  # Base 10: a leading zero would read as octal in (( )), and 08 would skip the check.
  REFUSE_BELOW_FREE_MB=$((10#$REFUSE_BELOW_FREE_MB))
  if [[ -n $JOURNAL_DIR ]]; then
    [[ -d $JOURNAL_DIR ]] || fail "--journal-dir is not a directory: $JOURNAL_DIR"
    JOURNALCTL_DIR_ARGS=("--directory=$JOURNAL_DIR")
  fi
  local os
  os="$(os_kind)"
  [[ $os == linux ]] || fail "Linux only (uses journalctl)"
}

# journalctl_or_fail WHAT ARG...: run journalctl, keep its stdout in JOURNALCTL_OUT, and
# exit 2 with its own message when it fails. journalctl(1): non-zero is failure.
journalctl_or_fail() {
  local what="$1" rc=0
  shift
  JOURNALCTL_OUT="$(journalctl "${JOURNALCTL_DIR_ARGS[@]+"${JOURNALCTL_DIR_ARGS[@]}"}" "$@" 2>"$JOURNALCTL_ERR")" || rc=$?
  local message
  message="$(<"$JOURNALCTL_ERR")"
  message="${message//$'\n'/ }"
  ((rc == 0)) || fail "journalctl $what exited $rc: $message"
  debug "journalctl $what said: $message"
}

# read_journal_bytes: set JOURNAL_BYTES to the bytes `journalctl --disk-usage` reports. Its line reads
# "Archived and active journals take up 2.4G in the file system."; the size is systemd's
# format_bytes: a number with a B, K, M, G, T, P or E suffix, to the base of 1024.
read_journal_bytes() {
  journalctl_or_fail --disk-usage --disk-usage
  local re='take up ([0-9]+([.][0-9]+)?)([BKMGTPE]) in the file system'
  [[ $JOURNALCTL_OUT =~ $re ]] || fail "could not read a size from journalctl --disk-usage: $JOURNALCTL_OUT"
  local value="${BASH_REMATCH[1]}" units=BKMGTPE
  # The unit's place in BKMGTPE is its power of 1024.
  local lower="${units%%"${BASH_REMATCH[3]}"*}"
  # awk's %d caps at 32-bit signed on some builds, so %.0f carries the product.
  JOURNAL_BYTES="$(awk -v v="$value" -v p="${#lower}" 'BEGIN { printf "%.0f\n", v * 1024 ^ p }')" ||
    fail "could not convert $value${BASH_REMATCH[3]} to bytes"
}

# journal_partition_dir: set PARTITION_DIR to the directory whose partition the free-space
# check measures.
journal_partition_dir() {
  if [[ -n $JOURNAL_DIR ]]; then
    PARTITION_DIR="$JOURNAL_DIR"
  elif [[ -d /var/log/journal ]]; then
    PARTITION_DIR=/var/log/journal
  elif [[ -d /run/log/journal ]]; then
    PARTITION_DIR=/run/log/journal
  else
    fail "no journal directory found (/var/log/journal or /run/log/journal); pass --journal-dir"
  fi
}

# check_free_space: exit 2, before any vacuum, when the journal's partition has less than
# REFUSE_BELOW_FREE_MB free.
check_free_space() {
  ((REFUSE_BELOW_FREE_MB > 0)) || return 0
  journal_partition_dir
  local dir="$PARTITION_DIR" out free_kb
  out="$(df -P -k -- "$dir")" || fail "could not read the free space of $dir (df failed)"
  # df -P: a header line, then "Filesystem 1024-blocks Used Available Capacity Mounted-on".
  free_kb="$(printf '%s\n' "$out" | awk 'NR == 2 { print $4 }')"
  is_integer "$free_kb" || fail "could not read the free space of $dir from df: $out"
  local free_mb=$((free_kb / 1024))
  report_set_count free_mb_before "$free_mb"
  ((free_mb >= REFUSE_BELOW_FREE_MB)) ||
    fail "not vacuuming: $free_mb MB free on the partition of $dir, below --refuse-below-free-mb $REFUSE_BELOW_FREE_MB; look into what filled it first (--refuse-below-free-mb 0 turns the check off)"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "system"
  report_set_param keep_time "$KEEP_TIME"
  report_set_param keep_size "$KEEP_SIZE"
  report_set_param apply "$APPLY"
  report_set_param refuse_below_free_mb "$REFUSE_BELOW_FREE_MB"
  report_set_param journal_dir "$JOURNAL_DIR"
  report_set_param dry_run "$DRY_RUN"
  validate_args
  dry_run_banner

  have journalctl || fail "journalctl not found (need a systemd-based host)"
  check_free_space

  local vacuum_args=()
  ((KEEP_TIME_SET == 0)) || vacuum_args+=("--vacuum-time=$KEEP_TIME")
  ((KEEP_SIZE_SET == 0)) || vacuum_args+=("--vacuum-size=$KEEP_SIZE")

  JOURNALCTL_ERR="$(mktemp)"
  cleanup_push rm -f -- "$JOURNALCTL_ERR"
  read_journal_bytes
  local before_bytes="$JOURNAL_BYTES"
  report_set_count bytes_before "$before_bytes"
  note "journal usage before: ${before_bytes} bytes"

  if ((APPLY == 0)) || would_run; then
    local shown=("journalctl" "${JOURNALCTL_DIR_ARGS[@]+"${JOURNALCTL_DIR_ARGS[@]}"}" "${vacuum_args[@]}")
    note "DRY-RUN: would run '${shown[*]}'"
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    return 0
  fi

  note "running journalctl ${vacuum_args[*]}"
  journalctl_or_fail vacuum "${vacuum_args[@]}"
  local line not_deleted=0
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == "Failed to "* ]] || continue
    not_deleted=$((not_deleted + 1))
    record_error "journalctl: $line"
  done <"$JOURNALCTL_ERR"

  read_journal_bytes
  local after_bytes="$JOURNAL_BYTES" freed_bytes
  # The active journal may grow while the vacuum runs; freed is never reported below 0.
  freed_bytes=$((before_bytes - after_bytes))
  ((freed_bytes >= 0)) || freed_bytes=0
  report_set_count bytes_after "$after_bytes"
  report_set_count bytes_freed "$freed_bytes"
  note "journal usage after: $after_bytes bytes (freed: $freed_bytes bytes)"

  if ((not_deleted > 0)); then
    report_set_count not_deleted "$not_deleted"
    fail "journalctl could not delete $not_deleted file(s) it meant to vacuum (run as root, or with write permission on the journal directory)"
  fi
  report_finalize "success" 0
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
