# shellcheck shell=bash
#
# args.sh: common CLI flag parsing helpers.
#
# Idempotent. Needs portable.sh and log.sh, which it sources. Provides a small parser that
# handles the universal flags every `utilifex` script gets for free:
#
#     -h, --help            print usage and exit 0
#         --version         print "$SCRIPT_NAME $UTILIFEX_VERSION" and exit 0
#     -n, --dry-run         set $DRY_RUN=1, whatever the environment held; a DRY_RUN from the
#                           environment that is not 0, 1 or empty is refused with exit 2
#         --json-report=PATH  set $JSON_REPORT_PATH=PATH (or next arg if no '='); a PATH
#                            output_check refuses (files.sh) ends the run here with exit 2,
#                            before any work
#         --log-level=LEVEL  set $UTILIFEX_LOG_LEVEL (DEBUG|INFO|WARN|ERROR, any case); any
#                            other value, here or in the environment, is refused with exit 2
#
# Where a universal flag is recognised is getopt(3)'s rule (man 3 getopt): "By default, getopt()
# permutes the contents of argv as it scans, so that eventually all the nonoptions are at the
# end", so a universal flag is recognised anywhere before `--`: before, between or after the
# operands and after a subcommand (`worktree-helper.sh clean --dry-run`). A script whose operands
# are a command line to run (strace-summary.sh) calls args_stop_at_first_operand, getopt's other
# form: "If the first character of optstring is '+' or the environment variable POSIXLY_CORRECT is
# set, then option processing stops as soon as a nonoption argument is encountered", as env,
# sudo, time and strace do, so `strace-summary.sh sort -n f` traces `sort -n f`. In both forms
# `--` ends the options and is kept, and an option's value is never read as a flag: the script
# names its value-taking options with args_value_options, and the word after one of them is its
# value whatever it looks like (`--source -h` is a --source of "-h"). Everything that is not a
# universal flag is left, in order, in $ARGS_REMAINING for the script's own case statement: its
# options and operands as given, then `--` and all that follows it.
#
# API:
#   args_value_options OPTION...   before args_parse_common: name the script's options that
#                                  take their value as the next word (the --foo=VALUE form
#                                  needs no entry, nor does a short option with its value
#                                  attached); kept in ARGS_VALUE_OPTIONS
#   args_stop_at_first_operand     before args_parse_common, in a script whose operands are a
#                                  command line to run: the first operand and every word after
#                                  it are the script's, universal flags included
#   args_parse_common "$@"         handle the universal flags; the rest go to $ARGS_REMAINING.
#                                  A held script (its header's `Status: held`, read from $0)
#                                  starts its --help with "HELD, not yet released: REASON"
#                                  and, on any other run, warns the same once, then runs; a
#                                  header whose Status is missing or is neither released nor
#                                  held ends the run with exit 2, naming the file, before
#                                  anything else (header_status, headers.sh)
#   args_print_version             print "$SCRIPT_NAME <version>"
#   require_value "$@"             in a value-taking option's case arm, before reading $2:
#                                  exit 2 with "option --foo requires a value" when $1 is last
#   require_choice NAME VALUE CHOICE...
#                                  exit 2 unless VALUE is one of CHOICE (exact match)
#   is_integer VALUE               portable.sh's, sourced here: 0 if VALUE is a whole number in
#                                  digits only, at most 2^63 - 1 (9223372036854775807)
#   require_integer NAME VALUE [MIN [MAX]]
#                                  exit 2 unless VALUE is such a whole number within MIN..MAX;
#                                  MIN and MAX are held to the same 64-bit bound.
#                                  Call it before VALUE reaches (( )), [[ -gt ]] or $(( )):
#                                  bash evaluates what it finds there, so `x[$(cmd)]` runs cmd,
#                                  and wraps a number past 2^63 - 1 without an error.
#                                  It does not strip a leading zero: use 10#VALUE in arithmetic.
#   is_number VALUE                0 if VALUE is digits with an optional fraction: 5, 0.5, 5., .5
#                                  (what sleep(1) and awk read as seconds); no sign, no exponent;
#                                  a whole part of at most 2^63 - 1
#   require_number NAME VALUE      exit 2 unless is_number VALUE
#   severity_rank LEVEL            rank of a --fail-on level, higher is more severe:
#                                  critical 50; error, high 40; warning, medium 30;
#                                  info, low 20; style, unknown, negligible 10. Any case.
#                                  Prints nothing and returns 1 for any other LEVEL.
#
# A value-taking option's arm:
#     --foo)
#       require_value "$@"
#       FOO="$2"
#       shift 2
#       ;;
#     --foo=*)
#       FOO="${1#*=}"
#       shift
#       ;;
#
# Usage:
#     . lib/bash/args.sh
#     usage() { cat <<EOF; ... EOF; }
#     args_value_options --foo
#     args_parse_common "$@"   # args_stop_at_first_operand before it, in a command wrapper
#     set -- "${ARGS_REMAINING[@]}"
#     # ... script-specific case parsing on $@: its options, wherever they stand among the
#     #     operands, and `--` with the operands after it ...

[[ -n ${_UTILIFEX_ARGS_LOADED:-} ]] && return 0
_UTILIFEX_ARGS_LOADED=1

# The 64-bit bound of is_integer and is_number is portable.sh's, the one parse_size keeps;
# the log levels are log.sh's.
# shellcheck source=portable.sh
. "${BASH_SOURCE[0]%/*}/portable.sh"
# shellcheck source=log.sh
. "${BASH_SOURCE[0]%/*}/log.sh"
# dry_run_validate, which args_parse_common calls first.
# shellcheck source=dryrun.sh
. "${BASH_SOURCE[0]%/*}/dryrun.sh"
# output_check, for --json-report.
# shellcheck source=files.sh
. "${BASH_SOURCE[0]%/*}/files.sh"
# header_field, for the script's own release status.
# shellcheck source=headers.sh
. "${BASH_SOURCE[0]%/*}/headers.sh"

# The caller's file name by parameter expansion: no command runs while the library loads.
if [[ -z ${SCRIPT_NAME:-} ]]; then
  SCRIPT_NAME="${BASH_SOURCE[1]:-utilifex}"
  SCRIPT_NAME="${SCRIPT_NAME##*/}"
fi
: "${UTILIFEX_VERSION:=}"
: "${DRY_RUN:=0}"
: "${JSON_REPORT_PATH:=}"

ARGS_REMAINING=()
ARGS_HELD_REASON=""
ARGS_VALUE_OPTIONS=()
ARGS_STOP_AT_OPERAND=0

# Walk up from the helper's location to find the repo's VERSION file.
_args_resolve_version() {
  if [[ -n ${UTILIFEX_VERSION:-} ]]; then
    printf '%s' "$UTILIFEX_VERSION"
    return 0
  fi
  # From this file's absolute directory: a relative one ("lib") never reaches "/", and
  # cutting its last part forever would never end.
  local src="${BASH_SOURCE[0]}" d
  [[ $src == */* ]] || src="./$src"
  d="$(cd -- "${src%/*}" && pwd)" || d=""
  while [[ -n $d && $d != "/" ]]; do
    if [[ -f "$d/VERSION" ]]; then
      local v
      v="$(<"$d/VERSION")"
      printf '%s' "${v//$'\n'/}"
      return 0
    fi
    d="${d%/*}"
  done
  printf 'unknown'
}

args_print_version() {
  local v
  v="$(_args_resolve_version)"
  printf '%s %s\n' "$SCRIPT_NAME" "$v"
}

args_value_options() {
  ARGS_VALUE_OPTIONS=("$@")
}

args_stop_at_first_operand() {
  ARGS_STOP_AT_OPERAND=1
}

# _args_takes_value WORD: 0 when WORD is one of ARGS_VALUE_OPTIONS.
_args_takes_value() {
  local option
  for option in "${ARGS_VALUE_OPTIONS[@]+"${ARGS_VALUE_OPTIONS[@]}"}"; do
    [[ $1 != "$option" ]] || return 0
  done
  return 1
}

# _args_release_status: set ARGS_HELD_REASON to the Held-Reason of the script being run ($0)
# when its header says `Status: held`, and to nothing for a released script or a file with no
# header (a test sourcing this file). A missing reason reads as "no reason given":
# threat-model-check reports that header, and the script is still said to be held. A header whose
# Status is missing or is neither value is neither state: exit 2 naming the file (header_status,
# headers.sh, the reader bin/install.sh uses too).
_args_release_status() {
  local status reason rc=0
  ARGS_HELD_REASON=""
  header_status status reason "$0" || rc=$?
  case "$rc" in
    0) [[ $status != held ]] || ARGS_HELD_REASON="$reason" ;;
    2) ;;
    *)
      printf '[ERROR] %s: %s; its header must say Status: released or Status: held\n' \
        "$0" "$HEADER_PROBLEM" >&2
      exit 2
      ;;
  esac
}

# _args_set_log_level SOURCE LEVEL: set UTILIFEX_LOG_LEVEL, or exit 2 naming SOURCE when LEVEL
# is not a level log.sh knows (it would otherwise be read as INFO).
_args_set_log_level() {
  if ! log_level_known "$2"; then
    printf '[ERROR] %s: invalid value "%s" (choose from: DEBUG, INFO, WARN, ERROR)\n' "$1" "$2" >&2
    exit 2
  fi
  UTILIFEX_LOG_LEVEL="$2"
}

args_parse_common() {
  ARGS_REMAINING=()
  _args_release_status
  dry_run_validate
  _args_set_log_level UTILIFEX_LOG_LEVEL "${UTILIFEX_LOG_LEVEL:-INFO}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h | --help)
        # The first line of a held script's help says it is held, and why.
        if [[ -n $ARGS_HELD_REASON ]]; then
          printf 'HELD, not yet released: %s\n' "$ARGS_HELD_REASON"
        fi
        if declare -F usage >/dev/null 2>&1; then
          usage
        else
          printf '%s: no usage() defined\n' "$SCRIPT_NAME" >&2
        fi
        exit 0
        ;;
      --version)
        args_print_version
        exit 0
        ;;
      -n | --dry-run)
        DRY_RUN=1
        shift
        ;;
      --json-report=*)
        JSON_REPORT_PATH="${1#*=}"
        shift
        ;;
      --json-report)
        require_value "$@"
        JSON_REPORT_PATH="$2"
        shift 2
        ;;
      --log-level=*)
        _args_set_log_level --log-level "${1#*=}"
        shift
        ;;
      --log-level)
        require_value "$@"
        _args_set_log_level --log-level "$2"
        shift 2
        ;;
      --)
        # Kept, so the script's own parser stops at it too.
        ARGS_REMAINING+=("$@")
        break
        ;;
      -?*)
        # One of the script's options: with its value when it takes one, which is never read
        # as a flag of its own.
        ARGS_REMAINING+=("$1")
        if _args_takes_value "$1" && [[ $# -gt 1 ]]; then
          ARGS_REMAINING+=("$2")
          shift
        fi
        shift
        ;;
      *)
        # An operand ("-" included). In a command wrapper it and every word after it are the
        # script's; otherwise it is kept in its place and the scan goes on, as getopt(3) does.
        if ((ARGS_STOP_AT_OPERAND == 1)); then
          ARGS_REMAINING+=("$@")
          break
        fi
        ARGS_REMAINING+=("$1")
        shift
        ;;
    esac
  done
  # The report is written when the run ends; a path it could not be written to is refused now,
  # before any work, rather than after the work is done.
  if [[ -n $JSON_REPORT_PATH ]] && ! output_check "$JSON_REPORT_PATH"; then
    printf '[ERROR] --json-report: cannot write %s; nothing was done\n' "$JSON_REPORT_PATH" >&2
    exit 2
  fi
  # At the level --log-level set: one line, on standard error, before any work.
  if [[ -n $ARGS_HELD_REASON ]]; then
    warn "held, not yet released: $ARGS_HELD_REASON"
  fi
  export DRY_RUN JSON_REPORT_PATH UTILIFEX_LOG_LEVEL
}

# require_value OPTION [VALUE ...]: called with the parser's "$@", so $1 is the
# option and $2, when there is one, its value. An empty value is a value.
require_value() {
  if [[ $# -lt 2 ]]; then
    printf '[ERROR] option %s requires a value\n' "${1:-}" >&2
    exit 2
  fi
}

require_choice() {
  local name="$1" value="$2" choice
  shift 2
  for choice in "$@"; do
    [[ $value == "$choice" ]] && return 0
  done
  local listed
  printf -v listed '%s, ' "$@"
  printf '[ERROR] option %s: invalid value "%s" (choose from: %s)\n' \
    "$name" "$value" "${listed%, }" >&2
  exit 2
}

# is_integer is portable.sh's, which the clock helpers there use as well.

require_integer() {
  local name="$1" value="${2-}" min="${3-}" max="${4-}" bound
  if [[ ! $value =~ ^[0-9]+$ ]]; then
    printf '[ERROR] option %s: "%s" is not a whole number\n' "$name" "$value" >&2
    exit 2
  fi
  if ! _utilifex_fits_int64 "$value"; then
    printf '[ERROR] option %s: %s is above the largest whole number this accepts, %s\n' \
      "$name" "$value" 9223372036854775807 >&2
    exit 2
  fi
  # The bounds reach arithmetic as well, so they are held to the same test.
  for bound in "$min" "$max"; do
    [[ -n $bound ]] || continue
    if [[ $bound =~ ^[0-9]+$ ]] && _utilifex_fits_int64 "$bound"; then continue; fi
    printf '[ERROR] option %s: the bound "%s" is not a whole number of 64 bits\n' "$name" "$bound" >&2
    exit 2
  done
  # 10# reads a leading zero as decimal; without it 08 is an invalid octal number.
  if [[ -n $min ]] && ((10#$value < 10#$min)); then
    printf '[ERROR] option %s: %s is below the minimum of %s\n' "$name" "$value" "$min" >&2
    exit 2
  fi
  if [[ -n $max ]] && ((10#$value > 10#$max)); then
    printf '[ERROR] option %s: %s is above the maximum of %s\n' "$name" "$value" "$max" >&2
    exit 2
  fi
}

# Digits with an optional fraction, either side of the point but not both empty, and a whole
# part of at most 2^63 - 1, as is_integer. Pattern matches: VALUE is never evaluated.
is_number() {
  [[ ${1-} =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] && _utilifex_fits_int64 "${1%%.*}"
}

require_number() {
  local name="$1" value="${2-}"
  is_number "$value" && return 0
  printf '[ERROR] option %s: "%s" is not a number\n' "$name" "$value" >&2
  exit 2
}

# The ordering cron-doctor.sh, compose-lint.sh and image-vuln-scan.sh each kept
# a private copy of: one scale for lint levels and one for vulnerability levels.
severity_rank() {
  case "${1,,}" in
    critical) printf '50\n' ;;
    error | high) printf '40\n' ;;
    warning | medium) printf '30\n' ;;
    info | low) printf '20\n' ;;
    style | unknown | negligible) printf '10\n' ;;
    *) return 1 ;;
  esac
}
