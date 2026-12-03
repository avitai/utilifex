#!/usr/bin/env bash
#
# Purpose: run promtool test rules across a directory tree
# Tags: prometheus, promtool, alerts, ci, testing
# Deps-Required: promtool
# Deps-Optional:
# OS: both
# Status: released
#
# Description:
#   `promtool test rules` takes test files, not directories or globs.
#   This wrapper:
#
#     - Walks --path looking for *test*.yml / *test*.yaml files (any
#       file name, a newline included).
#     - Runs `promtool test rules` against each in turn.
#     - Aggregates per-file pass/fail counts.
#     - Optionally writes a JUnit XML for CI consumption, with one
#       testcase per test file, built from promtool's exit status.
#     - Emits a schema-v1 JSON report.
#
#   promtool exiting 1 is a failed test file (Prometheus documents 1 for
#   input promtool rejects; a test file it cannot load counts the same).
#   Any other non-zero status, no test file found, or a directory find
#   cannot read means the run could not check everything: exit 2.
#
# Examples:
#   promtool-test-runner.sh --path tests/prometheus
#   promtool-test-runner.sh --path tests/prometheus --junit-out /tmp/p.xml
#
# Exit codes:
#   0  every test file passed
#   1  at least one test file failed
#   2  invalid arguments, no test file found, a directory that could not be
#      read, promtool failing to run, or a JUnit file that could not be written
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
JUNIT_OUT=""
INCLUDE_PATTERN='*test*.y*ml'

# Filled by collect_files.
FILES=()
FIND_ERRORS=()
# Filled by run_tests.
PASSED=0
FAILED=0
BROKEN=0
JUNIT_CASES=""

usage() {
  cat <<USAGE
$SCRIPT_NAME: run \`promtool test rules\` recursively across a directory.

Usage:
  $SCRIPT_NAME --path DIR [--junit-out PATH] [--pattern GLOB] [OPTIONS]

Options:
  --path DIR           Root directory to scan (default: .).
  --junit-out PATH     Write a merged JUnit XML for CI.
  --pattern GLOB       Override the test-file glob (default: '*test*.y*ml').

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Exit codes:
  0   every test file passed
  1   at least one test file failed (promtool exited 1)
  2   no test file found, a directory find could not read, promtool
      exiting with another status, or a JUnit file not written

Notes:
  Only \`promtool\` is required. The wrapper handles the directory walk
  and result aggregation that promtool itself doesn't.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --junit-out --path --pattern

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
      --junit-out)
        require_value "$@"
        JUNIT_OUT="$2"
        shift 2
        ;;
      --junit-out=*)
        JUNIT_OUT="${1#*=}"
        shift
        ;;
      --pattern)
        require_value "$@"
        INCLUDE_PATTERN="$2"
        shift 2
        ;;
      --pattern=*)
        INCLUDE_PATTERN="${1#*=}"
        shift
        ;;
      *) die "Unknown arg: $1" ;;
    esac
  done
  [[ -n $ROOT_PATH ]] || die "option --path: empty value"
  [[ -n $INCLUDE_PATTERN ]] || die "option --pattern: empty value"
}

# XML 1.0 allows tab, newline and carriage return among the control characters and
# no other, not even as a character reference; the rest are replaced with "?".
printf -v _XML_INVALID '%b' '\001\002\003\004\005\006\007\010\013\014\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037'

_xml_text() {
  local s="$1"
  s=${s//["$_XML_INVALID"]/?}
  # The replacements are quoted: with bash 5.2's patsub_replacement (on by
  # default), an unquoted & in the replacement stands for the matched text.
  s=${s//&/"&amp;"}
  s=${s//</"&lt;"}
  s=${s//>/"&gt;"}
  printf '%s' "$s"
}

# An attribute value also escapes the quote and the whitespace an XML parser would
# otherwise normalise to a space.
_xml_attr() {
  local s
  s="$(_xml_text "$1")"
  s=${s//\"/"&quot;"}
  s=${s//$'\n'/"&#10;"}
  s=${s//$'\r'/"&#13;"}
  s=${s//$'\t'/"&#9;"}
  printf '%s' "$s"
}

# run_one FILE: run promtool on FILE and add its testcase to JUNIT_CASES.
run_one() {
  local f="$1" out rc=0 name first cdata
  out="$(promtool test rules "$f" 2>&1)" || rc=$?
  name="$(_xml_attr "$f")"
  first="${out%%$'\n'*}"
  case "$rc" in
    0)
      PASSED=$((PASSED + 1))
      note "PASS $f"
      JUNIT_CASES+="    <testcase name=\"$name\" classname=\"promtool\" />"$'\n'
      return 0
      ;;
    1)
      FAILED=$((FAILED + 1))
      warn "FAIL $f"
      report_add_error "$f: $first"
      ;;
    *)
      BROKEN=$((BROKEN + 1))
      warn "ERROR $f (promtool exited $rc)"
      report_add_error "$f: promtool exited $rc: $first"
      ;;
  esac
  [[ -z $out ]] || printf '%s\n' "$out" | sed 's/^/  /' >&2
  # "]]>" would end the CDATA section early: split it across two sections.
  cdata="$(_xml_text_cdata "$out")"
  local case_xml
  printf -v case_xml '    <testcase name="%s" classname="promtool">\n%s\n    </testcase>\n' \
    "$name" "      <failure message=\"promtool exited $rc\"><![CDATA[$cdata]]></failure>"
  JUNIT_CASES+="$case_xml"
}

_xml_text_cdata() {
  local s="$1"
  s=${s//["$_XML_INVALID"]/?}
  printf '%s' "${s//]]>/]]]]><![CDATA[>}"
}

# junit_dir_ready: create the JUnit report's directory.
junit_dir_ready() {
  local dir=. rc=0
  [[ $JUNIT_OUT != */* ]] || dir="${JUNIT_OUT%/*}/"
  mkdir -p -- "$dir" || rc=$?
  ((rc == 0)) || fail "could not create $dir for the JUnit report (mkdir exited $rc)"
}

# write_junit: the JUnit file, written beside its target and renamed over it (files.sh).
write_junit() {
  local tmp rc=0
  junit_dir_ready
  output_begin tmp "$JUNIT_OUT" || fail "could not write the JUnit report $JUNIT_OUT"
  {
    printf '<?xml version="1.0" encoding="UTF-8"?>\n'
    printf '<testsuites>\n'
    printf '  <testsuite name="promtool" tests="%d" failures="%d" errors="%d">\n' \
      $((PASSED + FAILED + BROKEN)) "$FAILED" "$BROKEN"
    printf '%s' "$JUNIT_CASES"
    printf '  </testsuite>\n'
    printf '</testsuites>\n'
  } >"$tmp" || rc=$?
  ((rc == 0)) || fail "could not write the JUnit report $JUNIT_OUT"
  output_commit "$tmp" "$JUNIT_OUT" || rc=$?
  ((rc == 0)) || fail "could not move the JUnit report into place at $JUNIT_OUT"
  note "wrote JUnit report to $JUNIT_OUT"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "monitoring"
  report_set_param path "$ROOT_PATH"
  report_set_param pattern "$INCLUDE_PATTERN"
  report_set_param junit_out "${JUNIT_OUT:-}"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner
  [[ -d $ROOT_PATH ]] || fail "path is not a directory: $ROOT_PATH"

  collect_files FILES FIND_ERRORS "$ROOT_PATH" -type f -name "$INCLUDE_PATTERN" ||
    fail "could not list the files under $ROOT_PATH: ${FIND_ERRORS[*]-no listing}"
  note "found ${#FILES[@]} test file(s)"
  report_set_count files_found "${#FILES[@]}"
  local e
  for e in "${FIND_ERRORS[@]+"${FIND_ERRORS[@]}"}"; do
    record_error "$e"
  done
  ((${#FILES[@]} > 0)) ||
    fail "no file named '$INCLUDE_PATTERN' under '$ROOT_PATH': nothing was checked"

  local f
  if would_run; then
    for f in "${FILES[@]}"; do
      note "DRY-RUN: would run: promtool test rules $f"
    done
    ((${#FIND_ERRORS[@]} == 0)) || fail "find could not read part of $ROOT_PATH"
    report_finalize dry-run 0
  else
    require promtool
    # The JUnit report is written after every test has run: a path it could not be written to
    # is refused now, before any test runs (files.sh, output_check).
    if [[ -n $JUNIT_OUT ]]; then
      junit_dir_ready
      output_check "$JUNIT_OUT" || fail "cannot write the JUnit report $JUNIT_OUT; nothing was run"
    fi
    for f in "${FILES[@]}"; do
      run_one "$f"
    done
    report_set_count passed "$PASSED"
    report_set_count failed "$FAILED"
    report_set_count errors "$BROKEN"
    [[ -z $JUNIT_OUT ]] || write_junit
    note "summary: $PASSED passed, $FAILED failed, $BROKEN not run across ${#FILES[@]} file(s)"
    ((${#FIND_ERRORS[@]} == 0)) || fail "find could not read part of $ROOT_PATH"
    ((BROKEN == 0)) || fail "promtool could not run $BROKEN test file(s)"
    if ((FAILED > 0)); then
      report_finalize failure 1
    else
      report_finalize success 0
    fi
  fi
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  ((FAILED == 0)) || return 1
}

main "$@"
