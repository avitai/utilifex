#!/usr/bin/env bash
#
# Purpose: convert Promtail configs to Grafana Alloy
# Tags: promtail, alloy, grafana, loki, deprecation, migration
# Deps-Required:
# Deps-Optional: alloy
# OS: both
# Status: released
#
# Description:
#   Promtail is end of life (EOL) as of March 2, 2026, and Grafana Alloy
#   is its successor
#   (https://grafana.com/docs/loki/latest/send-data/promtail/). This
#   wrapper converts Promtail configs to Alloy configs:
#
#     1. Walks --path looking for Promtail YAML configs (default match
#        glob: 'promtail*.y*ml'), any file name, a newline included.
#     2. For each FILE, runs `alloy convert --source-format=promtail
#        --output=<tmp> FILE` and moves the result to FILE<suffix>
#        (default FILE.alloy), so a failed conversion leaves any earlier
#        output as it was. A conversion is moved into place only when it
#        is not empty and `alloy fmt` can parse it: alloy convert exiting
#        0 having written nothing, or written something that is not Alloy
#        syntax, is a failed conversion. An existing FILE<suffix> is kept,
#        and the run exits 2, unless --overwrite is given.
#     3. Reports per-file conversion status (ok / warning / fail) and
#        emits a schema-v1 JSON report. A conversion that printed to
#        stderr but succeeded is counted as a warning.
#
#   Hand-conversion guidance is in recipes/promtail-eol-migration.md.
#
# Examples:
#   promtail-to-alloy.sh --path /etc/promtail
#   promtail-to-alloy.sh --path . --suffix .alloy --json-report=/tmp/m.json
#
# Exit codes:
#   0  every config found was converted (or none was found)
#   2  invalid arguments, alloy missing, a conversion alloy refused or
#      that was empty or unparseable, an output left in place without
#      --overwrite, or a directory find could not read
#   130 interrupted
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

ROOT_PATH="."
PATTERN='promtail*.y*ml'
SUFFIX='.alloy'
OVERWRITE=0

EOL_URL="https://grafana.com/docs/loki/latest/send-data/promtail/"

# Filled by collect_files.
FILES=()
FIND_ERRORS=()
# Filled by convert_one.
CONVERTED=0
WARNED=0
FAILED=0
SKIPPED_EXISTING=0

usage() {
  cat <<USAGE
$SCRIPT_NAME: convert Promtail configs to Grafana Alloy.

Promtail is end of life (EOL) as of March 2, 2026; Grafana Alloy is its
successor. See $EOL_URL

Runs 'alloy convert --source-format=promtail' against every Promtail YAML
it finds and writes the result beside it as FILE<suffix>. A conversion is
written only when it is not empty and 'alloy fmt' can parse it (syntax
only: fmt does not check that components are configured properly); an
empty or unparseable one is a failed conversion and the old FILE<suffix>
is kept.

Usage:
  $SCRIPT_NAME [--path DIR] [--pattern GLOB] [--suffix EXT] [--overwrite] [OPTIONS]

Options:
  --path DIR        Root to scan for Promtail configs (default: .).
  --pattern GLOB    Filename glob to match (default: 'promtail*.y*ml').
  --suffix EXT      Suffix appended to the converted Alloy file
                    (default: '.alloy', so 'promtail.yml' -> 'promtail.yml.alloy').
                    Must not be empty or hold a '/'.
  --overwrite       Replace an existing FILE<suffix>. Without it, an existing
                    one is kept and the exit status is 2.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Exit codes:
  0   every config found was converted (or none was found)
  2   invalid arguments, alloy missing, a conversion alloy refused or that
      was empty or unparseable, an existing output kept, or a directory
      find could not read

Notes:
  - Requires 'alloy' on \$PATH for actual conversion. With --dry-run,
    the script lists what it would convert without invoking alloy.
  - The output is Alloy configuration syntax, not a drop-in for
    promtail.yaml. Alloy's converter covers Promtail v2.8.x configs.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --path --pattern --suffix

parse_local_flags() {
  local args=("$@")
  set -- "${args[@]+"${args[@]}"}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --path)
        require_value "$@"
        ROOT_PATH="$2"
        shift 2
        ;;
      --path=*)
        ROOT_PATH="${1#*=}"
        shift
        ;;
      --pattern)
        require_value "$@"
        PATTERN="$2"
        shift 2
        ;;
      --pattern=*)
        PATTERN="${1#*=}"
        shift
        ;;
      --suffix)
        require_value "$@"
        SUFFIX="$2"
        shift 2
        ;;
      --suffix=*)
        SUFFIX="${1#*=}"
        shift
        ;;
      --overwrite)
        OVERWRITE=1
        shift
        ;;
      *) die "Unknown arg: $1" ;;
    esac
  done
  [[ -n $ROOT_PATH ]] || die "option --path: empty value"
  [[ -n $PATTERN ]] || die "option --pattern: empty value"
  # An empty suffix makes the output the source itself; a "/" puts it elsewhere.
  [[ -n $SUFFIX && $SUFFIX != */* ]] ||
    die "option --suffix: must be non-empty and hold no '/', got '$SUFFIX'"
}

# conversion_problem VAR TMP: set VAR to what is wrong with the conversion in TMP, or to
# nothing when it is fit to move into place. alloy convert exiting 0 is not enough:
# it can exit 0 having written nothing, and an empty file moved into place would replace a
# working conversion with a config that does nothing, so it is a failure. Grafana's fmt page:
# "The command fails if the file being formatted has syntactically incorrect Alloy
# configuration"; fmt prints the formatted file, which is not wanted here, and it "doesn't
# validate whether Alloy components are configured properly", so this checks syntax only.
conversion_problem() {
  local -n _cp_problem="$1"
  local tmp="$2" rc=0 err
  _cp_problem=""
  if [[ ! -s $tmp ]]; then
    _cp_problem="alloy convert exited 0 but wrote nothing"
    return 0
  fi
  # The formatted text fmt prints is not needed: only whether it could parse the file.
  err="$(alloy fmt "$tmp" 2>&1 >/dev/null)" || rc=$?
  ((rc == 0)) ||
    _cp_problem="alloy fmt could not parse the conversion (exited $rc): ${err%%$'\n'*}"
}

# convert_one FILE: convert into a temporary file beside FILE<suffix>, then move it
# there (files.sh), so a failed conversion leaves no partial output. Grafana documents
# no exit statuses for `alloy convert`, only that it "fails if the source configuration
# has syntactically incorrect configuration": anything but 0 is a failed conversion.
convert_one() {
  local f="$1" out="$1$SUFFIX" tmp err fmt_err rc=0
  if [[ -e $out || -L $out ]] && ((OVERWRITE == 0)); then
    SKIPPED_EXISTING=$((SKIPPED_EXISTING + 1))
    warn "KEEP $out exists (pass --overwrite to replace it)"
    report_add_error "$out exists; not overwritten"
    return 0
  fi
  if ! output_begin tmp "$out"; then
    FAILED=$((FAILED + 1))
    report_add_error "$f: could not create a temporary file beside $out"
    return 0
  fi
  # FILE never starts with "-": collect_files puts "./" before a ROOT that does, and
  # Grafana's documentation names no end-of-options marker for alloy.
  err="$(alloy convert --source-format=promtail --output="$tmp" "$f" 2>&1)" || rc=$?
  if ((rc != 0)); then
    FAILED=$((FAILED + 1))
    warn "FAIL $f (alloy convert exited $rc): ${err%%$'\n'*}"
    report_add_error "$f: alloy convert exited $rc: ${err%%$'\n'*}"
    rm -f -- "$tmp"
    return 0
  fi
  conversion_problem fmt_err "$tmp"
  if [[ -n $fmt_err ]]; then
    FAILED=$((FAILED + 1))
    warn "FAIL $f: $fmt_err"
    report_add_error "$f: $fmt_err"
    rm -f -- "$tmp"
    return 0
  fi
  output_commit "$tmp" "$out" || rc=$?
  if ((rc != 0)); then
    FAILED=$((FAILED + 1))
    report_add_error "$f: could not move the conversion to $out (mv exited $rc)"
    return 0
  fi
  if [[ -n $err ]]; then
    WARNED=$((WARNED + 1))
    warn "WARN $f -> $out: ${err%%$'\n'*}"
    report_add_warning "$f: ${err%%$'\n'*}"
  else
    CONVERTED=$((CONVERTED + 1))
    note "OK   $f -> $out"
  fi
}

finish() {
  report_set_count converted "$CONVERTED"
  report_set_count warned "$WARNED"
  report_set_count failed "$FAILED"
  report_set_count skipped_existing "$SKIPPED_EXISTING"
  note "summary: $CONVERTED converted, $WARNED with warnings, $FAILED failed," \
    "$SKIPPED_EXISTING kept"
  ((${#FIND_ERRORS[@]} == 0)) || fail "find could not read part of $ROOT_PATH"
  ((FAILED == 0)) || fail "$FAILED conversion(s) failed"
  ((SKIPPED_EXISTING == 0)) || fail "$SKIPPED_EXISTING output(s) exist; pass --overwrite"
  report_finalize success 0
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "monitoring"
  report_set_param path "$ROOT_PATH"
  report_set_param pattern "$PATTERN"
  report_set_param suffix "$SUFFIX"
  report_set_param overwrite "$OVERWRITE"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner
  [[ -d $ROOT_PATH ]] || fail "path is not a directory: $ROOT_PATH"

  collect_files FILES FIND_ERRORS "$ROOT_PATH" -type f -name "$PATTERN" ||
    fail "could not list the files under $ROOT_PATH: ${FIND_ERRORS[*]-no listing}"
  note "found ${#FILES[@]} Promtail config(s)"
  report_set_count files_found "${#FILES[@]}"
  local e f
  for e in "${FIND_ERRORS[@]+"${FIND_ERRORS[@]}"}"; do
    record_error "$e"
  done
  ((${#FILES[@]} > 0)) || note "(no matching files; pattern '$PATTERN' under '$ROOT_PATH')"

  if would_run; then
    for f in "${FILES[@]+"${FILES[@]}"}"; do
      note "DRY-RUN: would run: alloy convert --source-format=promtail --output=${f}${SUFFIX} $f"
    done
    ((${#FIND_ERRORS[@]} == 0)) || fail "find could not read part of $ROOT_PATH"
    report_finalize dry-run 0
  else
    if ((${#FILES[@]} > 0)) && ! have alloy; then
      fail "alloy not installed; cannot run conversions. See https://grafana.com/docs/alloy/latest/set-up/install/"
    fi
    for f in "${FILES[@]+"${FILES[@]}"}"; do
      convert_one "$f"
    done
    finish
  fi
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
