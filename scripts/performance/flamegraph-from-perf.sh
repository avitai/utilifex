#!/usr/bin/env bash
#
# Purpose: capture perf samples and turn them into a flamegraph SVG
# Tags: perf, flamegraph, profile, performance
# Deps-Required: perf
# Deps-Optional: inferno-flamegraph inferno-collapse-perf flamegraph.pl stackcollapse-perf.pl
# OS: linux
# Status: released
#
# Description:
#   Wraps the standard "perf record, perf script, stackcollapse,
#   flamegraph" pipeline into one command. Picks the renderer that is
#   installed, before recording anything:
#
#     1. inferno-flamegraph + inferno-collapse-perf (Rust port; faster)
#     2. flamegraph.pl + stackcollapse-perf.pl (the original Perl)
#
#   Either attach to a PID (--pid 1234), sampling it for --duration
#   seconds (default 10), or run a command (-- ./bin args), sampling
#   it until it exits. Sampling is at --freq Hz (default 99), on CPU
#   only, with call graphs (perf record -g). The SVG is written to a
#   temporary file and moved to --output only once it is complete.
#
#   perf record exits with the profiled command's own status when it
#   runs a command, so a non-zero status there with samples recorded
#   is reported as a warning about the command; the graph is still
#   drawn. With --pid, a non-zero perf status is a failure.
#
# Examples:
#   flamegraph-from-perf.sh --pid 1234 --duration 30 --output /tmp/p.svg
#   flamegraph-from-perf.sh --output /tmp/p.svg -- ./build/server
#
# Exit status: 0 SVG written; 2 invalid arguments, no renderer, or
# perf or the renderer failed (nothing is written to --output).
#
# Permissions:
#   perf_event_open(2) on /proc/sys/kernel/perf_event_paranoid: "2
#   allow only user-space measurements", "1 allow both kernel and user
#   measurements", "0 allow access to CPU-specific data but not raw
#   tracepoint samples", "-1 no restrictions". A value above 2 is not
#   described there; some distributions' kernels use it to refuse
#   unprivileged use of perf altogether. CAP_PERFMON lifts these limits.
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
DURATION=10
FREQ=99
OUTPUT=""
TARGET_CMD=()
PARANOID_FILE=/proc/sys/kernel/perf_event_paranoid

usage() {
  cat <<USAGE
$SCRIPT_NAME: perf samples to a flamegraph SVG.

Usage:
  $SCRIPT_NAME [OPTIONS] (--pid PID | -- COMMAND [ARG ...])

Options:
  --pid PID                  Attach to an existing PID.
  --duration SEC             With --pid, how long to sample (default: 10).
  --freq HZ                  Sampling frequency, a whole number (default: 99).
  --output PATH              SVG output path (default: ./flamegraph.svg); its
                             directory must exist.
  -- COMMAND [ARG ...]       Run COMMAND under perf and sample it, and the
                             processes it starts, until it exits.

Universal options, anywhere before -- (after it, the command's own):
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Exit status: 0 SVG written; 2 invalid arguments, no renderer, or perf
or the renderer failed.

Notes:
  - Picks inferno-flamegraph if installed; falls back to flamegraph.pl.
  - perf_event_open(2): kernel.perf_event_paranoid 2 allows user-space
    samples only; kernel frames need 1 or less, or CAP_PERFMON. A value
    above 2 can refuse perf to unprivileged users entirely. See
    recipes/cpu-flamegraph-walkthrough.md for the trade-off.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --duration --freq --output --pid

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
      --freq)
        require_value "$@"
        FREQ="$2"
        shift 2
        ;;
      --freq=*)
        FREQ="${1#*=}"
        shift
        ;;
      --output)
        require_value "$@"
        OUTPUT="$2"
        shift 2
        ;;
      --output=*)
        OUTPUT="${1#*=}"
        shift
        ;;
      --)
        shift
        TARGET_CMD=("$@")
        return 0
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

# Exit 2 on any option value perf or sleep would refuse or misread.
validate_args() {
  if [[ -z $PID && ${#TARGET_CMD[@]} -eq 0 ]]; then
    fail "must specify --pid PID or '-- COMMAND'"
  fi
  if [[ -n $PID && ${#TARGET_CMD[@]} -gt 0 ]]; then
    fail "specify --pid OR '-- COMMAND', not both"
  fi
  # is_integer and is_number, not their require_ forms: fail also writes the report.
  if [[ -n $PID ]] && { ! is_integer "$PID" || ((10#$PID == 0)); }; then
    fail "--pid must be a positive integer, got: $PID"
  fi
  is_number "$DURATION" || fail "--duration must be a number of seconds, got: $DURATION"
  if ! is_integer "$FREQ" || ((10#$FREQ == 0)); then
    fail "--freq must be a positive whole number, got: $FREQ"
  fi
  [[ -n $OUTPUT ]] || OUTPUT="$PWD/flamegraph.svg"
  [[ ! -d $OUTPUT ]] || fail "--output is a directory: $OUTPUT"
  local out_dir
  out_dir="$(dirname -- "$OUTPUT")"
  [[ -d $out_dir ]] || fail "--output directory does not exist: $out_dir"
}

# Pick stackcollapse + flamegraph pair: prefer inferno (Rust).
detect_toolchain() {
  if have inferno-collapse-perf && have inferno-flamegraph; then
    printf 'inferno'
  elif have stackcollapse-perf.pl && have flamegraph.pl; then
    printf 'perl'
  else
    printf 'none'
  fi
}

# render TOOLCHAIN STACKS_FILE SVG_FILE: fail unless the pipeline exits 0 and writes an SVG.
render() {
  local toolchain="$1" stacks="$2" svg="$3" rc=0
  case "$toolchain" in
    inferno) inferno-collapse-perf <"$stacks" | inferno-flamegraph >"$svg" || rc=$? ;;
    perl) stackcollapse-perf.pl "$stacks" | flamegraph.pl >"$svg" || rc=$? ;;
  esac
  ((rc == 0)) || fail "the $toolchain renderer exited $rc"
  [[ -s $svg ]] || fail "the $toolchain renderer wrote an empty SVG"
}

# The kernel's perf_event_paranoid, for the message when perf is refused.
paranoid_note() {
  local level
  if [[ -r $PARANOID_FILE ]] && level="$(<"$PARANOID_FILE")"; then
    printf 'kernel.perf_event_paranoid is %s; see perf_event_open(2)' "$level"
  else
    printf 'kernel.perf_event_paranoid could not be read'
  fi
}

# record PERF_DATA: run perf record; fail unless it left samples it is safe to render.
record() {
  local perf_data="$1" rc=0
  local perf_args=(record -F "$FREQ" -g -o "$perf_data")
  if [[ -n $PID ]]; then
    perf_args+=(--pid "$PID" -- sleep "$DURATION")
  else
    perf_args+=(-- "${TARGET_CMD[@]}")
  fi
  note "running perf record (freq=${FREQ}Hz)..."
  perf "${perf_args[@]}" || rc=$?
  local paranoid
  paranoid="$(paranoid_note)"
  if [[ ! -s $perf_data ]]; then
    fail "perf record exited $rc and recorded no samples ($paranoid)"
  fi
  if ((rc != 0)); then
    # builtin-record.c: with a command, perf exits with that command's status.
    [[ -z $PID ]] || fail "perf record exited $rc ($paranoid)"
    warn "the profiled command exited $rc; rendering the samples recorded"
    report_add_warning "the profiled command exited $rc"
  fi
}

main() {
  # args_parse_common stops at `--`, so the command after it keeps its own flags.
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "performance"
  report_set_param pid "${PID:-}"
  report_set_param duration "$DURATION"
  report_set_param freq "$FREQ"
  report_set_param has_target_cmd "$((${#TARGET_CMD[@]} > 0 ? 1 : 0))"
  report_set_param dry_run "$DRY_RUN"
  validate_args
  report_set_param output "$OUTPUT"

  dry_run_banner
  if would_run; then
    local shown
    if [[ -n $PID ]]; then
      shown="--pid $PID -- sleep $DURATION"
    else
      shown="-- $(printf '%q ' "${TARGET_CMD[@]}")"
    fi
    note "DRY-RUN: would run: perf record -F $FREQ -g -o <temporary file> $shown"
    note "DRY-RUN: would render flamegraph SVG to $OUTPUT"
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    return 0
  fi

  have perf || fail "perf not found: install your distribution's linux-tools or linux-perf package"
  local toolchain
  toolchain="$(detect_toolchain)"
  [[ $toolchain != none ]] ||
    fail "no flamegraph renderer found; install one of: 'cargo install inferno' OR https://github.com/brendangregg/FlameGraph"

  local work svg_tmp
  work="$(mktemp -d)"
  cleanup_push rm -rf -- "$work"
  output_begin svg_tmp "$OUTPUT" || fail "could not create a temporary file beside $OUTPUT"

  record "$work/perf.data"
  note "expanding samples via perf script..."
  perf script -i "$work/perf.data" >"$work/perf.script" ||
    fail "perf script exited $? reading the recorded samples"
  note "rendering with $toolchain"
  render "$toolchain" "$work/perf.script" "$svg_tmp"
  output_commit "$svg_tmp" "$OUTPUT" || fail "could not move the SVG to $OUTPUT"

  local size
  size="$(file_size "$OUTPUT")" || fail "could not read the size of $OUTPUT"
  note "wrote flamegraph: $OUTPUT ($size bytes)"
  report_set_count flamegraph_bytes "$size"
  report_finalize "success" 0
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
