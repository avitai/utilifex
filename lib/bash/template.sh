#!/usr/bin/env bash
#
# Purpose: <one-line description of what this script does>
# Tags: <comma,separated,tags>
# Deps-Required: <space separated commands, e.g. rsync curl jq>
# Deps-Optional: <space separated commands, e.g. pv parallel>
# OS: <linux|darwin|both>
# Status: held
# Held-Reason: new: not yet reviewed
#
# Description:
#   <Multi-line description. What problem does this solve? What does it
#   leave alone? Reference the relevant guide under docs/ for context.>
#
# Examples:
#   $(basename "$0") -h
#   $(basename "$0") --dry-run --json-report=/tmp/report.json
#
# Exit codes (docs/style.md, "Reporting what could not be done"):
#   0  success
#   1  a finding: the run did its whole job and has something to report
#   2  the job could not be done in full (invalid args, a missing dep, a failure)
#   130 interrupted (SIGHUP, SIGINT or SIGTERM)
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

# Locate lib/bash/ relative to this script's directory.
# Override with $UTILIFEX_LIB_BASH if the script lives outside the repo.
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
# shellcheck source=/dev/null
. "$LIB_BASH/files.sh"

usage() {
  cat <<EOF
$SCRIPT_NAME: <one-line description>

Usage:
  $SCRIPT_NAME [OPTIONS] <required-arg>

Universal options, anywhere before --:
  -h, --help                Show this help and exit
      --version             Print version and exit
  -n, --dry-run             Print what would run; do not change anything
      --json-report=PATH    Emit a machine-readable JSON report to PATH
      --log-level=LEVEL     DEBUG | INFO (default) | WARN | ERROR

Script-specific options:
  <add yours here>

Examples:
  $SCRIPT_NAME --dry-run example
EOF
}

# Every option of this script that takes its value as the next word, so that args_parse_common
# never reads that value as a universal flag (`--example -h` is an --example of "-h"). A
# universal flag is recognised anywhere before `--`, among the operands too. A script whose
# operands are a command line to run adds args_stop_at_first_operand, so the flags stop there.
args_value_options

main() {
  args_parse_common "$@"
  set -- "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      # A value-taking option is named to args_value_options, checks for its value before
      # reading it, and checks a number before any arithmetic reads it (require_integer,
      # require_number):
      #   --example)
      #     require_value "$@"
      #     require_integer --example "$2" 1
      #     EXAMPLE="$2"
      #     shift 2
      #     ;;
      # An operand, wherever it stands, and `--` with the operands after it:
      #   --) shift; OPERANDS+=("$@"); break ;;
      #   *) OPERANDS+=("$1"); shift ;;
      *) die "unknown argument: $1" ;;
    esac
  done

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "<category>"

  dry_run_banner
  note "starting $SCRIPT_NAME"

  # ---- script-specific work goes here ----
  # When the job cannot be done: fail "what could not be done" [STATUS]
  # When one item of several cannot be done: record_error "what"; finish; exit 2.
  # Files under a directory: collect_files FILES ERRORS DIR -type f -name '*.conf'
  # An output written whole or not at all: output_begin tmp OUT; ... >"$tmp"; output_commit "$tmp" OUT
  # An output written only at the end: output_check OUT || fail "..." here, before any work
  # A path handed to a command that has no "--" (find): path_operand p "$PATH_ARG"; find "$p" ...
  # A dry run changes nothing: every command that changes state goes through xrun
  # A temporary file removed however the run ends: tmp="$(mktemp)"; cleanup_push rm -f -- "$tmp"

  report_finalize success 0
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
