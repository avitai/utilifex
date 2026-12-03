#!/usr/bin/env bash
#
# Purpose: validate JSON / YAML / TOML / XML config files in a tree
# Tags: config, json, yaml, toml, xml, validate, lint
# Deps-Required: find sort
# Deps-Optional: xmllint
# Python-Environment: required
# OS: both
# Status: held
# Held-Reason: duplicate keys in a mapping reached only through a YAML merge pass, and a symlinked file is skipped without a word.
#
# Description:
#   Walks --path and validates every config file by extension (in any
#   letter case):
#
#     .json           -> json.load, refusing NaN, Infinity and -Infinity
#                        (RFC 8259 section 6) and a name repeated within
#                        one object
#     .yaml / .yml    -> PyYAML's safe loader, every document of a
#                        multi-document file, refusing a mapping key
#                        repeated within one mapping
#     .toml           -> tomllib
#     .xml            -> xmllint --noout (well-formed; no schema)
#
#   JSON, YAML and TOML are read by src/utilifex/config_check.py under
#   the clone's own interpreter, .venv/bin/python, the one bin/install.sh
#   runs a Python script with: `uv sync --locked` gives it PyYAML. Without
#   that interpreter or its library such a file cannot be validated, and
#   the run says so and exits 2.
#
#   Per-file pass/fail with the parser's first error line. Schema-v1
#   JSON report. Designed as a pre-commit hook.
#
#   yq is not used: mikefarah's yq accepts a repeated mapping key without
#   a word (mikefarah/yq#2228). A file whose validator is missing or
#   fails to run is counted as unchecked rather than as failed; so is a
#   directory find cannot read.
#
# Exit status: 0 every file checked and valid; 1 every file checked
# and one or more invalid; 2 invalid arguments, or a file or directory
# that could not be checked.
#
# Examples:
#   config-validator.sh --path .
#   config-validator.sh --path config/ --json-report=/tmp/cfg.json
#   config-validator.sh --path . --include-pattern '*.yaml'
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
INCLUDE_PATTERN=""
SKIP_DIRS=(.git node_modules .venv venv __pycache__ site .ruff_cache .pytest_cache)
WORK=""
FILES=()
FIND_ERRORS=()
FIND_ERRORS_TEXT=""
RUN_STATUS=0

# The clone this script belongs to: lib/bash/ is CLONE_ROOT/lib/bash. Its interpreter reads JSON,
# YAML and TOML (src/utilifex/config_check.py, which says what "valid" means for each).
CLONE_ROOT="$(cd -- "$LIB_BASH/../.." && pwd)"
CLONE_PYTHON="$CLONE_ROOT/.venv/bin/python"
CONFIG_CHECK="$CLONE_ROOT/src/utilifex/config_check.py"
SYNC_HINT="run: cd $CLONE_ROOT && uv sync --locked"

usage() {
  cat <<USAGE
$SCRIPT_NAME: validate JSON / YAML / TOML / XML files in a tree.

Usage:
  $SCRIPT_NAME [--path DIR] [--include-pattern GLOB] [OPTIONS]

Options:
  --path DIR              Root to scan (default: .).
  --include-pattern GLOB  Only validate files matching this glob
                          (default: every recognized extension).

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

What "valid" means:
  .json         JSON as RFC 8259 defines it: no NaN,
                Infinity or -Infinity (section 6), and no name repeated
                within one object (section 4: names "SHOULD be unique").
  .yaml, .yml   Every document parses with PyYAML's safe loader (YAML 1.1
                tags), and no mapping repeats a key; a "<<" merge key may
                be overridden.
  .toml         TOML 1.0, read by tomllib.
  .xml          Well-formed, read by xmllint --noout; no DTD or schema.

JSON, YAML and TOML are read by the clone's own interpreter,
.venv/bin/python, which \`uv sync --locked\` builds with PyYAML; no
python3 on PATH is used.

Exit status: 0 all valid; 1 one or more files invalid; 2 invalid
arguments, or a file or directory that could not be checked (a missing
validator or Python environment, one that failed to run, an unreadable
directory).

Notes:
  - Skips $(printf '%s ' "${SKIP_DIRS[@]}")
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --include-pattern --path

parse_local_flags() {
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
      --include-pattern)
        require_value "$@"
        INCLUDE_PATTERN="$2"
        shift 2
        ;;
      --include-pattern=*)
        INCLUDE_PATTERN="${1#*=}"
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

# run_validator CMD...: run it with stderr in the work directory; set RC and MESSAGE (the
# first 200 characters of its stderr, on one line).
run_validator() {
  RC=0
  "$@" 2>"$WORK/stderr" >/dev/null || RC=$?
  local text
  text="$(<"$WORK/stderr")"
  text="${text//$'\n'/ }"
  MESSAGE="${text:0:200}"
}

# python_check KIND FILE: set RESULT from config_check.py under the clone's interpreter, isolated
# (-I: neither the current directory nor PYTHONPATH is searched, so no file in the tree being
# checked is imported). Its status: 0 valid; 4 invalid, the reason on stderr; 3 its parser module
# could not be imported; anything else left the file unchecked.
python_check() {
  local label="${1^^}"
  if [[ ! -x $CLONE_PYTHON || ! -f $CONFIG_CHECK ]]; then
    RESULT=unchecked
    MESSAGE="cannot validate $label: no Python environment at $CLONE_ROOT/.venv ($SYNC_HINT)"
    return 0
  fi
  run_validator "$CLONE_PYTHON" -I "$CONFIG_CHECK" "$1" "$2"
  case "$RC" in
    0) RESULT=ok ;;
    4) RESULT=fail ;;
    3)
      RESULT=unchecked
      MESSAGE="cannot validate $label: $(parser_name "$1") is not installed in $CLONE_ROOT/.venv ($SYNC_HINT): $MESSAGE"
      ;;
    *) RESULT=unchecked MESSAGE="the $1 validator did not run (exit $RC): $MESSAGE" ;;
  esac
}

# parser_name KIND: the module config_check.py imports for KIND.
parser_name() {
  case "$1" in
    yaml) printf 'PyYAML' ;;
    toml) printf 'tomllib' ;;
    *) printf 'json' ;;
  esac
}

# xml_check FILE: set RESULT from xmllint's DIAGNOSTICS codes: 1 to 4 describe the document
# (unclassified, DTD, validation, not well-formed); any other is xmllint's own failure.
xml_check() {
  if ! have xmllint; then
    RESULT=unchecked MESSAGE="xmllint not installed"
    return 0
  fi
  # The path never starts with a dash: find_files puts ./ before a --path that does.
  run_validator xmllint --noout "$1"
  case "$RC" in
    0) RESULT=ok ;;
    1 | 2 | 3 | 4) RESULT=fail ;;
    *) RESULT=unchecked MESSAGE="xmllint exited $RC: $MESSAGE" ;;
  esac
}

# validate_one FILE: set RESULT to ok, fail or unchecked, and MESSAGE.
validate_one() {
  local f="$1" ext
  ext="${f##*.}"
  RESULT="" MESSAGE=""
  if [[ ! -r $f ]]; then
    RESULT=unchecked MESSAGE="cannot be read"
    return 0
  fi
  case "${ext,,}" in
    json) python_check json "$f" ;;
    yaml | yml) python_check yaml "$f" ;;
    toml) python_check toml "$f" ;;
    xml) xml_check "$f" ;;
    *) RESULT=unchecked MESSAGE="no validator for .$ext" ;;
  esac
}

# find_files: FILES gets the candidate files with a config extension, FIND_ERRORS what find
# could not read (files.sh). The skip list prunes directories below --path by name;
# -mindepth 1 keeps it from matching --path itself.
find_files() {
  local prune=() d match=(-type f) found=() f
  for d in "${SKIP_DIRS[@]}"; do
    ((${#prune[@]} == 0)) || prune+=(-o)
    prune+=(-name "$d")
  done
  [[ -z $INCLUDE_PATTERN ]] || match+=(-name "$INCLUDE_PATTERN")
  collect_files found FIND_ERRORS "$ROOT_PATH" -mindepth 1 \( -type d \( "${prune[@]}" \) -prune \) \
    -o \( "${match[@]}" \) || fail "could not list the files under $ROOT_PATH: ${FIND_ERRORS[*]-no listing}"
  FILES=()
  for f in "${found[@]+"${found[@]}"}"; do
    case "${f,,}" in
      *.json | *.yaml | *.yml | *.toml | *.xml) FILES+=("$f") ;;
    esac
  done
}

# join_find_errors: FIND_ERRORS_TEXT gets FIND_ERRORS on one line, "; " between two.
join_find_errors() {
  printf -v FIND_ERRORS_TEXT '%s; ' "${FIND_ERRORS[@]}"
  FIND_ERRORS_TEXT="${FIND_ERRORS_TEXT%; }"
}

# finish OK FAIL UNCHECKED: write the counts and the report; set RUN_STATUS to the exit
# status. Returned by main, not by finish: a function that fails inside main is taken by
# the ERR trap as a command that failed, which ends the run with 2.
finish() {
  local ok="$1" failed="$2" unchecked="$3" rc=0 status=success
  report_set_count ok "$ok"
  report_set_count failed "$failed"
  report_set_count unchecked "$unchecked"
  if ((${#FIND_ERRORS[@]} > 0)); then
    join_find_errors
    record_error "some directories could not be read: $FIND_ERRORS_TEXT"
  fi
  if ((unchecked > 0 || ${#FIND_ERRORS[@]} > 0)); then
    rc=2 status=failure
  elif ((failed > 0)); then
    rc=1 status=failure
  fi
  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  note "summary: ok=$ok fail=$failed unchecked=$unchecked"
  RUN_STATUS="$rc"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "text-processing"
  report_set_param path "$ROOT_PATH"
  report_set_param include_pattern "${INCLUDE_PATTERN:-}"
  report_set_param dry_run "$DRY_RUN"
  [[ -d $ROOT_PATH ]] || fail "path is not a directory: $ROOT_PATH"
  WORK="$(mktemp -d)"
  cleanup_push rm -rf -- "$WORK"

  dry_run_banner
  find_files
  note "found ${#FILES[@]} candidate config file(s)"
  report_set_count files_found "${#FILES[@]}"

  local f
  if would_run; then
    for f in "${FILES[@]+"${FILES[@]}"}"; do
      note "DRY-RUN: would validate $f"
    done
    if ((${#FIND_ERRORS[@]} > 0)); then
      join_find_errors
      fail "some directories could not be read: $FIND_ERRORS_TEXT"
    fi
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    return 0
  fi

  local ok=0 failed=0 unchecked=0
  for f in "${FILES[@]+"${FILES[@]}"}"; do
    validate_one "$f"
    case "$RESULT" in
      ok)
        ok=$((ok + 1))
        note "OK   $f"
        ;;
      fail)
        failed=$((failed + 1))
        warn "FAIL $f: $MESSAGE"
        report_add_error "$f: $MESSAGE"
        ;;
      *)
        unchecked=$((unchecked + 1))
        warn "UNCHECKED $f: $MESSAGE"
        report_add_error "$f: not checked: $MESSAGE"
        ;;
    esac
  done
  finish "$ok" "$failed" "$unchecked"
  return "$RUN_STATUS"
}

main "$@"
