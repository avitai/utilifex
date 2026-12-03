#!/usr/bin/env bash
#
# Purpose: wrap hyperfine with CI-friendly defaults and a stable JSON contract
# Tags: benchmark, hyperfine, performance, ci
# Deps-Required: hyperfine
# Deps-Optional:
# OS: both
# Status: released
#
# Description:
#   Drives `hyperfine` with sensible benchmark defaults and emits two
#   artifacts:
#
#     - The hyperfine-native JSON (--export-json), preserved as-is
#       for `bench-regression-check.py` to consume. hyperfine writes it
#       (and the Markdown export) to a temporary file beside the
#       destination, which replaces the destination only when the run
#       succeeds: a run that fails part way leaves the previous export.
#     - The utilifex schema-v1 JSON report, with the command count and
#       hyperfine's exit status, so dashboards see one consistent shape.
#
#   Default behavior: --warmup 3, --min-runs 10. For very fast
#   commands (<5ms) pass --shell-none to skip the shell-startup
#   overhead correction. The commands reach hyperfine after a `--`,
#   so one that starts with a dash is benchmarked, not read as an
#   option.
#
# Exit status: 0 hyperfine finished and wrote every export asked for;
# 2 invalid arguments, hyperfine missing, or hyperfine failed (for
# example because a benchmarked command exited non-zero) or did not
# write an export.
#
# Examples:
#   hyperfine-runner.sh --command 'rg foo' --command 'grep -r foo'
#   hyperfine-runner.sh --command './bin' --warmup 5 --min-runs 20 \
#       --hyperfine-json /tmp/hf.json --json-report=/tmp/r.json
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

COMMANDS=()
WARMUP=3
MIN_RUNS=10
MAX_RUNS=0
SHELL_NONE=0
HYPERFINE_JSON=""
MARKDOWN_OUT=""
PREPARE=""

usage() {
  cat <<USAGE
$SCRIPT_NAME: drive hyperfine with CI-friendly defaults.

Usage:
  $SCRIPT_NAME --command CMD [--command CMD ...] [OPTIONS]

Options:
  --command CMD              Repeatable. The shell command(s) to benchmark.
  --warmup N                 Pre-runs before timing (default: 3).
  --min-runs N               Minimum timed runs (default: 10).
  --max-runs N               Maximum timed runs, at least --min-runs
                             (0 = let hyperfine decide).
  --shell-none               Pass --shell=none for very fast commands (<5ms).
  --prepare CMD              Run CMD before each timed run (cache reset etc.).
  --hyperfine-json PATH      Path for hyperfine's native JSON.
  --markdown-out PATH        Path for hyperfine's Markdown summary.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

The exports replace PATH only when hyperfine finished: a run that fails
part way leaves the previous export as it was.

Exit status: 0 hyperfine finished; 2 invalid arguments, or hyperfine was
missing, failed or did not write an export.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --command --hyperfine-json --markdown-out --max-runs --min-runs --prepare \
  --warmup

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --command)
        require_value "$@"
        COMMANDS+=("$2")
        shift 2
        ;;
      --command=*)
        COMMANDS+=("${1#*=}")
        shift
        ;;
      --warmup)
        require_value "$@"
        WARMUP="$2"
        shift 2
        ;;
      --warmup=*)
        WARMUP="${1#*=}"
        shift
        ;;
      --min-runs)
        require_value "$@"
        MIN_RUNS="$2"
        shift 2
        ;;
      --min-runs=*)
        MIN_RUNS="${1#*=}"
        shift
        ;;
      --max-runs)
        require_value "$@"
        MAX_RUNS="$2"
        shift 2
        ;;
      --max-runs=*)
        MAX_RUNS="${1#*=}"
        shift
        ;;
      --shell-none)
        SHELL_NONE=1
        shift
        ;;
      --prepare)
        require_value "$@"
        PREPARE="$2"
        shift 2
        ;;
      --prepare=*)
        PREPARE="${1#*=}"
        shift
        ;;
      --hyperfine-json)
        require_value "$@"
        HYPERFINE_JSON="$2"
        shift 2
        ;;
      --hyperfine-json=*)
        HYPERFINE_JSON="${1#*=}"
        shift
        ;;
      --markdown-out)
        require_value "$@"
        MARKDOWN_OUT="$2"
        shift 2
        ;;
      --markdown-out=*)
        MARKDOWN_OUT="${1#*=}"
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

# validate_args: exit 2 on any value hyperfine would refuse or the script would misread.
validate_args() {
  ((${#COMMANDS[@]} > 0)) || fail "at least one --command is required"
  local c
  for c in "${COMMANDS[@]}"; do
    [[ -n ${c//[[:space:]]/} ]] || fail "--command may not be empty"
  done
  # is_integer, not require_integer: fail also writes the report.
  is_integer "$WARMUP" || fail "--warmup must be a whole number, got: $WARMUP"
  if ! is_integer "$MIN_RUNS" || ((10#$MIN_RUNS == 0)); then
    fail "--min-runs must be a whole number of 1 or more, got: $MIN_RUNS"
  fi
  is_integer "$MAX_RUNS" || fail "--max-runs must be a whole number, got: $MAX_RUNS"
  # Base 10: the values reach (( )), where a leading zero would read as octal.
  WARMUP=$((10#$WARMUP)) MIN_RUNS=$((10#$MIN_RUNS)) MAX_RUNS=$((10#$MAX_RUNS))
  ((MAX_RUNS == 0 || MAX_RUNS >= MIN_RUNS)) ||
    fail "--max-runs ($MAX_RUNS) is below --min-runs ($MIN_RUNS)"
}

# check_export LABEL TMP DEST: when an export was asked for (TMP is not empty), exit 2 if
# hyperfine left TMP empty, else move TMP over DEST.
check_export() {
  [[ -n $2 ]] || return 0
  [[ -s $2 ]] || fail "hyperfine exited 0 but wrote no $1; $3 was left as it was"
  output_commit "$2" "$3" || fail "could not move the $1 to $3"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "performance"
  report_set_param warmup "$WARMUP"
  report_set_param min_runs "$MIN_RUNS"
  report_set_param max_runs "$MAX_RUNS"
  report_set_param shell_none "$SHELL_NONE"
  report_set_param hyperfine_json "${HYPERFINE_JSON:-}"
  report_set_param markdown_out "${MARKDOWN_OUT:-}"
  report_set_param command_count "${#COMMANDS[@]}"
  report_set_param dry_run "$DRY_RUN"
  validate_args

  dry_run_banner

  local hf_args=(--warmup "$WARMUP" --min-runs "$MIN_RUNS")
  ((MAX_RUNS == 0)) || hf_args+=(--max-runs "$MAX_RUNS")
  ((SHELL_NONE == 0)) || hf_args+=(--shell=none)
  [[ -z $PREPARE ]] || hf_args+=(--prepare "$PREPARE")

  if would_run; then
    local shown shown_args=("${hf_args[@]}")
    [[ -z $HYPERFINE_JSON ]] || shown_args+=(--export-json="$HYPERFINE_JSON")
    [[ -z $MARKDOWN_OUT ]] || shown_args+=(--export-markdown="$MARKDOWN_OUT")
    printf -v shown '%q ' "${shown_args[@]}" -- "${COMMANDS[@]}"
    note "DRY-RUN: would run: hyperfine ${shown% }"
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    return 0
  fi

  have hyperfine || fail "hyperfine not found: install it with 'cargo install hyperfine' or your distribution's package"
  local out dir json_tmp="" markdown_tmp=""
  for out in "$HYPERFINE_JSON" "$MARKDOWN_OUT"; do
    [[ -n $out ]] || continue
    dir=.
    [[ $out != */* ]] || dir="${out%/*}/"
    mkdir -p -- "$dir" || fail "could not create the directory of $out"
    # Refused now, not after the benchmarks have run.
    output_check "$out" || fail "cannot write the export $out; nothing was benchmarked"
  done
  # hyperfine creates each export file when it starts and rewrites it after every benchmark
  # (src/export/mod.rs, v1.19.0: "results are written to all file targets (to always have
  # them up to date, even if a benchmark fails)"). So it writes to a temporary file beside
  # each export, which replaces the export only when the whole run succeeded: a run that
  # fails part way leaves the previous export as it was. The `=` form passes a temporary
  # name that starts with a dash as the option's value.
  if [[ -n $HYPERFINE_JSON ]]; then
    output_begin json_tmp "$HYPERFINE_JSON" ||
      fail "could not create a temporary file beside $HYPERFINE_JSON; nothing was benchmarked"
    hf_args+=(--export-json="$json_tmp")
  fi
  if [[ -n $MARKDOWN_OUT ]]; then
    output_begin markdown_tmp "$MARKDOWN_OUT" ||
      fail "could not create a temporary file beside $MARKDOWN_OUT; nothing was benchmarked"
    hf_args+=(--export-markdown="$markdown_tmp")
  fi
  hf_args+=(-- "${COMMANDS[@]}")

  note "running hyperfine on ${#COMMANDS[@]} command(s)..."
  local rc=0
  hyperfine "${hf_args[@]}" || rc=$?
  report_set_count commands "${#COMMANDS[@]}"
  report_set_count hyperfine_exit "$rc"
  # hyperfine documents no exit statuses; any non-zero one means the benchmark did not finish.
  ((rc == 0)) || fail "hyperfine exited $rc; the exports were left as they were"
  check_export "JSON export" "$json_tmp" "$HYPERFINE_JSON"
  check_export "Markdown export" "$markdown_tmp" "$MARKDOWN_OUT"

  report_finalize "success" 0
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
