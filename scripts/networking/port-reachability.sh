#!/usr/bin/env bash
#
# Purpose: parallel TCP-port reachability probe with timing
# Tags: tcp, port, probe, networking, ci
# Deps-Required:
# Deps-Optional: timeout nc
# OS: both
# Status: released
#
# Description:
#   Probes one or more host:port pairs in parallel and reports per-
#   target results. With timeout(1) present, each probe opens the
#   port through bash's /dev/tcp/<host>/<port> under that timeout;
#   without it, each probe is `nc -z -w`. With neither there is no way
#   to bound a connect, and the run exits 2 without probing.
#
#   A target is host:port, or [IPv6-address]:port. A target that is
#   not a usable host name or address with a port from 1 to 65535 is
#   refused before any probe runs: it is reported, the other targets
#   are still probed, and the run exits 2. A host is letters, digits,
#   '.', '-' and '_' (or an address), so no target reaches a probe
#   as an option or as shell text.
#
#   Latency is the time from starting a probe to its answer, measured
#   with bash's EPOCHREALTIME (bash 5.0 or later); on an older bash it
#   is not measured and the report says so.
#
#   Designed for "is the deploy target / DB / registry actually
#   reachable from this host?" CI checks.
#
# Examples:
#   port-reachability.sh --target db.local:5432 --target redis.local:6379
#   port-reachability.sh --target '[::1]:22' --timeout 1
#   port-reachability.sh --targets-file targets.txt --concurrency 16 \
#       --json-report=/tmp/probe.json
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
. "$LIB_BASH/targets.sh"

TARGETS=()
TARGETS_FILE=""
TIMEOUT_S=3
CONCURRENCY=8
PROBE=""
# timeout(1) or gtimeout, for the dev_tcp probe (timeout_command, portable.sh).
TIMEOUT_CMD=""
HOSTS=()
PORTS=()
INVALID=0

# shellcheck disable=SC2317 # called by args_parse_common (lib/bash/args.sh) for --help
# shellcheck disable=SC2329 # args_parse_common calls usage for -h and --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: parallel TCP port reachability probe.

Usage:
  $SCRIPT_NAME --target HOST:PORT [--target HOST:PORT ...]
               [--targets-file PATH] [--timeout SEC] [--concurrency N]
               [OPTIONS]

Options:
  --target HOST:PORT    Repeatable. One target; an IPv6 address goes in brackets,
                        as in [::1]:22.
  --targets-file PATH   File with one HOST:PORT per line; '#' comments and blank
                        lines are skipped, surrounding spaces are trimmed.
  --timeout SEC         Per-target timeout, a whole number of seconds (default: 3).
  --concurrency N       Parallel probes (default: 8).

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Notes:
  - Probes with bash /dev/tcp under timeout(1); without timeout(1), with
    'nc -z -w'. With neither, exits 2 without probing.
  - Latency figures cover the reachable targets.
  - Exits 0 if every target was reachable, 1 if any was not, 2 if any
    target was refused as invalid or any probe could not run.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --concurrency --target --targets-file --timeout

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --target)
        require_value "$@"
        TARGETS+=("$2")
        shift 2
        ;;
      --target=*)
        TARGETS+=("${1#*=}")
        shift
        ;;
      --targets-file)
        require_value "$@"
        TARGETS_FILE="$2"
        shift 2
        ;;
      --targets-file=*)
        TARGETS_FILE="${1#*=}"
        shift
        ;;
      --timeout)
        require_value "$@"
        TIMEOUT_S="$2"
        shift 2
        ;;
      --timeout=*)
        TIMEOUT_S="${1#*=}"
        shift
        ;;
      --concurrency)
        require_value "$@"
        CONCURRENCY="$2"
        shift 2
        ;;
      --concurrency=*)
        CONCURRENCY="${1#*=}"
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  require_integer --timeout "$TIMEOUT_S" 1
  require_integer --concurrency "$CONCURRENCY" 1
  # Base 10: both reach (( )) or a tool, where a leading zero would read as octal.
  TIMEOUT_S=$((10#$TIMEOUT_S)) CONCURRENCY=$((10#$CONCURRENCY))
}

# read_targets_file: append the file's targets to TARGETS.
read_targets_file() {
  [[ -f $TARGETS_FILE && -r $TARGETS_FILE ]] ||
    fail "targets file not found or not readable: $TARGETS_FILE"
  local line stripped
  while IFS= read -r line || [[ -n $line ]]; do
    stripped="${line#"${line%%[![:space:]]*}"}"
    stripped="${stripped%"${stripped##*[![:space:]]}"}"
    [[ -z $stripped || $stripped == \#* ]] && continue
    TARGETS+=("$stripped")
  done <"$TARGETS_FILE"
}

# label HOST PORT: the target as a user writes it, brackets around an IPv6 address.
label() {
  if [[ $1 == *:* ]]; then
    printf '[%s]:%s' "$1" "$2"
  else
    printf '%s:%s' "$1" "$2"
  fi
}

# check_targets: split TARGETS into HOSTS and PORTS; report and count each one refused.
check_targets() {
  local t shown
  for t in "${TARGETS[@]+"${TARGETS[@]}"}"; do
    if parse_host_port "$t"; then
      HOSTS+=("$TARGET_HOST")
      PORTS+=("$TARGET_PORT")
    else
      INVALID=$((INVALID + 1))
      printf -v shown '%q' "$t"
      record_error "invalid target: $shown"
    fi
  done
}

# choose_probe: set PROBE to the tool that can bound a connect.
choose_probe() {
  # shellcheck disable=SC2310 # timeout_command's status is read: 1 is neither tool installed
  if TIMEOUT_CMD="$(timeout_command)"; then
    PROBE="dev_tcp"
  elif have nc; then
    PROBE="nc"
  else
    fail "neither timeout(1) (nor gtimeout) nor nc(1) is installed: no way to bound a connect"
  fi
  report_set_param probe "$PROBE"
}

# now_us: microseconds since the epoch from bash's EPOCHREALTIME, nothing on bash < 5.
# The separator in EPOCHREALTIME follows the locale, so every non-digit is dropped.
now_us() {
  local t="${EPOCHREALTIME:-}"
  printf '%s' "${t//[!0-9]/}"
}

# first_reason FILE: the text after the last ": " on the first line of FILE (the error
# bash or nc printed), or "no message".
first_reason() {
  local first=""
  if [[ -s $1 ]]; then
    IFS= read -r first <"$1" || [[ -n $first ]]
  fi
  first="${first##*: }"
  printf '%s' "${first:-no message}"
}

# probe_dev_tcp HOST PORT ERRFILE: prints "ok|fail|error REASON". timeout(1) documents
# 124 "if COMMAND times out", 125 "if the timeout command itself fails", 126 "if COMMAND
# is found but cannot be invoked", 127 if it cannot be found, and COMMAND's own status
# otherwise; bash's redirection to /dev/tcp fails with 1.
probe_dev_tcp() {
  local host="$1" port="$2" errfile="$3" rc=0 reason
  # shellcheck disable=SC2016 # $1 and $2 belong to the inner shell: data, not code
  LC_ALL=C "$TIMEOUT_CMD" "$TIMEOUT_S" "$BASH" -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" \
    </dev/null >/dev/null 2>"$errfile" || rc=$?
  case "$rc" in
    0) printf 'ok connected' ;;
    124) printf 'fail timed out after %ss' "$TIMEOUT_S" ;;
    1)
      reason="$(first_reason "$errfile")"
      if [[ $reason == "No such file or directory" ]]; then
        # A bash built without network redirections opens /dev/tcp as a file.
        printf 'error this bash has no /dev/tcp'
      else
        printf 'fail %s' "$reason"
      fi
      ;;
    125 | 126 | 127) printf 'error timeout(1) could not run the probe (status %s)' "$rc" ;;
    *) printf 'error the probe ended with status %s' "$rc" ;;
  esac
}

# probe_nc HOST PORT ERRFILE: prints "ok|fail|error REASON". nc(1): "-w timeout
# Connections which cannot be established or are idle timeout after timeout seconds";
# with -z it exits 0 on a connection and 1 when there is none.
probe_nc() {
  local host="$1" port="$2" errfile="$3" rc=0 reason
  nc -z -w "$TIMEOUT_S" -- "$host" "$port" </dev/null >/dev/null 2>"$errfile" || rc=$?
  case "$rc" in
    0) printf 'ok connected' ;;
    1)
      reason="$(first_reason "$errfile")"
      printf 'fail %s' "$reason"
      ;;
    *) printf 'error nc ended with status %s' "$rc" ;;
  esac
}

# probe_one HOST PORT ERRFILE: prints one result line, "STATE MICROSECONDS REASON",
# with "-" for a time that could not be measured.
probe_one() {
  local host="$1" port="$2" errfile="$3" start end result elapsed="-"
  start="$(now_us)"
  case "$PROBE" in
    dev_tcp) result="$(probe_dev_tcp "$host" "$port" "$errfile")" ;;
    nc) result="$(probe_nc "$host" "$port" "$errfile")" ;;
    *) result="error no probe tool chosen" ;;
  esac
  end="$(now_us)"
  if [[ -n $start && -n $end ]]; then
    elapsed=$((10#$end - 10#$start))
  fi
  printf '%s %s %s\n' "${result%% *}" "$elapsed" "${result#* }"
}

# run_probes WORKDIR: run every probe, CONCURRENCY at a time, each writing WORKDIR/I.out.
run_probes() {
  local work="$1" i running=0
  for i in "${!HOSTS[@]}"; do
    probe_one "${HOSTS[i]}" "${PORTS[i]}" "$work/$i.err" >"$work/$i.out" &
    running=$((running + 1))
    if ((running >= CONCURRENCY)); then
      # A probe job's own status is not its result: the result is the line it writes,
      # and a job that wrote none is counted as an error by tally_results.
      wait -n || :
      running=$((running - 1))
    fi
  done
  wait
}

# tally_results WORKDIR: log each result and set the counts.
tally_results() {
  local work="$1" i state us reason shown ms
  local ok=0 down=0 errors=0 timed=0 total_ms=0 max_ms=0
  for i in "${!HOSTS[@]}"; do
    shown="$(label "${HOSTS[i]}" "${PORTS[i]}")"
    state=""
    if [[ -s $work/$i.out ]]; then
      read -r state us reason <"$work/$i.out" || [[ -n $state ]]
    fi
    case "$state" in
      ok)
        ok=$((ok + 1))
        if [[ $us == - ]]; then
          note "OK   $shown"
        else
          ms=$((us / 1000))
          timed=$((timed + 1))
          total_ms=$((total_ms + ms))
          if ((ms > max_ms)); then
            max_ms="$ms"
          fi
          note "OK   $shown  ${ms}ms"
        fi
        ;;
      fail)
        down=$((down + 1))
        warn "FAIL $shown ($reason)"
        report_add_error "$shown: $reason"
        ;;
      error)
        errors=$((errors + 1))
        warn "ERROR $shown: $reason"
        report_add_error "$shown: $reason"
        ;;
      *)
        errors=$((errors + 1))
        warn "ERROR $shown: the probe ended without a result"
        report_add_error "$shown: the probe ended without a result"
        ;;
    esac
  done
  report_set_count reachable "$ok"
  report_set_count unreachable "$down"
  report_set_count errors "$errors"
  if ((timed > 0)); then
    report_set_count latency_avg_ms "$((total_ms / timed))"
    report_set_count latency_max_ms "$max_ms"
  elif ((ok > 0)); then
    report_add_warning "latency not measured: this bash has no EPOCHREALTIME"
  fi
  TALLY_DOWN="$down"
  TALLY_ERRORS="$errors"
  note "summary: $ok reachable / $down unreachable / $errors could not be probed / $INVALID invalid"
}

# finish RC: write the report and exit RC.
finish() {
  local rc="$1" status="success"
  ((rc == 0)) || status="failure"
  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  exit "$rc"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "networking"
  report_set_param timeout "$TIMEOUT_S"
  report_set_param concurrency "$CONCURRENCY"
  report_set_param targets_file "${TARGETS_FILE:-}"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner

  [[ -z $TARGETS_FILE ]] || read_targets_file
  ((${#TARGETS[@]} > 0)) || fail "no targets (pass --target or --targets-file)"
  check_targets
  report_set_param target_count "${#TARGETS[@]}"
  report_set_count probed "${#HOSTS[@]}"
  report_set_count invalid "$INVALID"

  if would_run; then
    local i shown
    for i in "${!HOSTS[@]}"; do
      shown="$(label "${HOSTS[i]}" "${PORTS[i]}")"
      note "DRY-RUN: would probe $shown (timeout=${TIMEOUT_S}s)"
    done
    ((INVALID == 0)) || finish 2
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    exit 0
  fi

  TALLY_DOWN=0
  TALLY_ERRORS=0
  if ((${#HOSTS[@]} > 0)); then
    choose_probe
    local work
    work="$(mktemp -d)"
    cleanup_push rm -rf -- "$work"
    run_probes "$work"
    tally_results "$work"
  fi

  if ((INVALID > 0 || TALLY_ERRORS > 0)); then
    finish 2
  elif ((TALLY_DOWN > 0)); then
    finish 1
  fi
  finish 0
}

main "$@"
