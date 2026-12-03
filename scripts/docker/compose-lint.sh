#!/usr/bin/env bash
#
# Purpose: lint Dockerfiles with hadolint and validate compose files in one pass
# Tags: docker, compose, hadolint, lint
# Deps-Required: jq
# Deps-Optional: hadolint docker docker-compose
# OS: both
# Status: held
# Held-Reason: files are found by a few fixed names, so others such as `Dockerfile.prod` and `docker-compose.override.yml` are not checked.
#
# Description:
#   Walks a directory (skipping .git, node_modules, .venv and venv) for Dockerfile-ish and
#   compose-ish files, then checks each:
#
#     - Dockerfile, *.Dockerfile, Containerfile  ->  hadolint --format json
#     - docker-compose.y?ml, compose.y?ml         ->  docker compose config --format json
#                                                    (or docker-compose config --quiet)
#
#   hadolint's JSON findings are counted by level (error, warning, info, style); a file with a
#   finding at or above --fail-on fails. hadolint's JSON output is always one array, "[]" when
#   clean (its formatter encodes the list of findings), so anything else, empty output included,
#   is a file that could not be checked. A compose file the validator rejects (non-zero exit)
#   fails, with the validator's first line of output in the report. `docker compose` must also
#   print the file it rendered as one JSON object with "services"; empty or other output is a
#   file that could not be checked. docker-compose (v1) has no --format, so a file it accepts
#   is judged by its exit status alone.
#
#   A directory find cannot read, hadolint or docker compose output that is not its JSON, a
#   hadolint that exits non-zero with no finding, and files found with no tool to check them
#   (no hadolint for a
#   Dockerfile; neither docker compose nor docker-compose for a compose file) are reported;
#   the rest is checked, and the run exits 2. Pass --skip-dockerfile or --skip-compose to leave
#   a kind of file out on purpose.
#
#   Exit status: 0 every file passed; 1 a file failed; 2 something could not be checked.
#
# Examples:
#   compose-lint.sh                                 # walk $PWD
#   compose-lint.sh --path ./services
#   compose-lint.sh --hadolint-config .hadolint.yaml
#   compose-lint.sh --fail-on warning              # stricter than default
#   compose-lint.sh --json-report=/tmp/lint.json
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
HADOLINT_CONFIG=""
FAIL_ON="error"
SKIP_DOCKERFILE=0
SKIP_COMPOSE=0
LEVELS=(error warning info style)

FILES_SCANNED=0
FILES_FAILED=0
UNCHECKED=0
declare -A FOUND=([error]=0 [warning]=0 [info]=0 [style]=0)

# shellcheck disable=SC2317 # called by args_parse_common for -h and --help
# shellcheck disable=SC2329 # args_parse_common calls usage for -h and --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: lint Dockerfiles + validate compose files in one pass.

Usage:
  $SCRIPT_NAME [--path DIR] [--hadolint-config PATH] [--fail-on LEVEL]
                [--skip-dockerfile] [--skip-compose] [OPTIONS]

Options:
  --path DIR                 Root directory to scan (default: \$PWD).
  --hadolint-config PATH     Path passed to hadolint --config.
  --fail-on LEVEL            Severity to fail on: error|warning|info|style, any case
                             (default: error).
  --skip-dockerfile          Don't run hadolint.
  --skip-compose             Don't run docker compose config.

Exit status: 0 all passed; 1 a file failed; 2 something could not be checked (an unreadable
directory, a missing hadolint or docker compose, output that could not be read).

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Notes:
  - 'docker compose config --format json' is preferred, and must print the rendered file as
    JSON; 'docker-compose config --quiet' is used when the docker CLI has no compose plugin, and
    is judged by its exit status alone (it has no --format).
  - hadolint must print its JSON array ("[]" when clean); empty or other output is exit 2.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --fail-on --hadolint-config --path

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    # --name=value is the same as --name value.
    if [[ $1 == --*=* ]]; then set -- "${1%%=*}" "${1#*=}" "${@:2}"; fi
    case "$1" in
      --path)
        require_value "$@"
        ROOT_PATH="$2"
        shift 2
        ;;
      --hadolint-config)
        require_value "$@"
        HADOLINT_CONFIG="$2"
        shift 2
        ;;
      --fail-on)
        require_value "$@"
        FAIL_ON="${2,,}"
        require_choice "$1" "$FAIL_ON" "${LEVELS[@]}"
        shift 2
        ;;
      --skip-dockerfile)
        SKIP_DOCKERFILE=1
        shift
        ;;
      --skip-compose)
        SKIP_COMPOSE=1
        shift
        ;;
      *) die "unknown argument: $1 (see --help)" ;;
    esac
  done
}

# unchecked MESSAGE: something could not be checked; the run goes on and exits 2.
unchecked() {
  record_error "$1"
  UNCHECKED=$((UNCHECKED + 1))
}

# find_files KIND ARRAY: fill ARRAY with the files of one kind under ROOT_PATH (files.sh).
# A directory find cannot read is reported and makes the run exit 2.
find_files() {
  local -a names errors=()
  if [[ $1 == dockerfile ]]; then
    names=(-iname Dockerfile -o -iname '*.Dockerfile' -o -iname Containerfile)
  else
    names=(-iname docker-compose.yml -o -iname docker-compose.yaml -o -iname compose.yml
      -o -iname compose.yaml)
  fi
  collect_files "$2" errors "$ROOT_PATH" \( -path '*/.git' -o -path '*/node_modules' \
    -o -path '*/.venv' -o -path '*/venv' \) -prune -o -type f \( "${names[@]}" \) ||
    fail "could not list the files under $ROOT_PATH: ${errors[*]-no listing}"
  local IFS=$'\n'
  ((${#errors[@]} == 0)) ||
    unchecked "find could not read everything under $ROOT_PATH: ${errors[*]}"
}

# lint_dockerfile FILE: hadolint one file and count its findings.
lint_dockerfile() {
  local file="$1" out rc=0 levels level file_max=0 rank
  local -a args=(--format json)
  if [[ -n $HADOLINT_CONFIG ]]; then args+=(--config "$HADOLINT_CONFIG"); fi
  FILES_SCANNED=$((FILES_SCANNED + 1))
  note "hadolint $file"
  out="$(hadolint "${args[@]}" "$file")" || rc=$? # 1 is a normal run with findings
  # Exactly one JSON array of findings, each with a level. Slurped, empty output is [], which
  # the length test refuses: jq alone reads no value from it and prints nothing, as for "[]".
  # jq prints the number of findings first, then their levels, so a jq that printed nothing is
  # not read as a file without findings.
  if ! levels="$(jq -r --slurp 'if length == 1 and (.[0] | type) == "array"
    then .[0] | map(.level) | (length, .[]) else error("not a hadolint JSON report") end' \
    <<<"$out")"; then
    unchecked "$file: hadolint (exit $rc) printed output that is not its JSON report"
    return 0
  fi
  local total="${levels%%$'\n'*}" seen=0
  if ! is_integer "$total"; then
    unchecked "$file: jq printed no number of findings for hadolint's report: '$total'"
    return 0
  fi
  [[ $levels == *$'\n'* ]] && levels="${levels#*$'\n'}" || levels=""
  while IFS= read -r level; do
    [[ -n $level ]] || continue
    seen=$((seen + 1))
    case "$level" in
      error | warning | info | style) ;;
      *)
        unchecked "$file: hadolint reported an unknown level \"$level\""
        return 0
        ;;
    esac
    FOUND[$level]=$((FOUND[$level] + 1))
    rank="$(severity_rank "$level")"
    ((rank <= file_max)) || file_max="$rank"
  done <<<"$levels"
  if ((seen != 10#$total)); then
    unchecked "$file: jq counted $total finding(s) in hadolint's report but printed $seen levels"
    return 0
  fi
  local fail_rank
  fail_rank="$(severity_rank "$FAIL_ON")"
  if ((file_max == 0 && rc != 0)); then
    unchecked "$file: hadolint exited $rc with no finding"
  elif ((file_max >= fail_rank)); then
    FILES_FAILED=$((FILES_FAILED + 1))
    warn "FAIL $file (findings at or above $FAIL_ON)"
    report_add_error "$file: hadolint findings at or above $FAIL_ON"
  else
    note "ok   $file"
  fi
}

# compose_validator: the command that validates a compose file, in VALIDATOR; empty when none.
compose_validator() {
  VALIDATOR=()
  # A docker CLI without its compose plugin fails `docker compose version`: then docker-compose.
  if have docker && docker compose version >/dev/null 2>&1; then
    VALIDATOR=(docker compose)
  elif have docker-compose; then
    VALIDATOR=(docker-compose)
  fi
}

# validate_compose FILE: one compose file. `docker compose` renders it as JSON, which must be
# one object with "services"; docker-compose (v1) has no --format and is judged by its status.
validate_compose() {
  local file="$1" out errors rc=0
  FILES_SCANNED=$((FILES_SCANNED + 1))
  note "compose validate $file"
  errors="$(mktemp)" || fail "cannot create a temporary file"
  cleanup_push rm -f -- "$errors"
  if [[ ${VALIDATOR[0]} == docker ]]; then
    out="$("${VALIDATOR[@]}" -f "$file" config --format json 2>"$errors")" || rc=$? # rejected
  else
    out="$("${VALIDATOR[@]}" -f "$file" config --quiet 2>"$errors")" || rc=$? # non-zero: rejected
  fi
  # One JSON object holding a "services" object. jq prints its answer, which is compared: jq's
  # -e status alone would take a jq that printed nothing for a yes (jq(1): -e exits 4 only "if
  # no valid result was ever produced", and a jq that exits 0 itself says nothing).
  local rendered=""
  if ((rc == 0)) && [[ ${VALIDATOR[0]} == docker ]]; then
    rendered="$(jq -r --slurp \
      'length == 1 and (.[0] | type) == "object" and (.[0].services | type) == "object"' \
      <<<"$out")" || rendered="" # jq refusing the text is the same answer as "no": not rendered
  fi
  if ((rc != 0)); then
    FILES_FAILED=$((FILES_FAILED + 1))
    warn "FAIL $file"
    out="$(<"$errors")${out:+$'\n'$out}"
    report_add_error "$file: compose validation failed: ${out%%$'\n'*}"
  elif [[ ${VALIDATOR[0]} == docker && $rendered != true ]]; then
    unchecked "$file: docker compose config exited 0 without printing the file as JSON"
  else
    note "ok   $file"
  fi
}

# check_kind KIND: find and check every file of one kind.
check_kind() {
  local kind="$1" file
  local -a files=()
  find_files "$kind" files
  ((${#files[@]} > 0)) || return 0
  note "found ${#files[@]} $kind file(s)"
  if would_run; then
    for file in "${files[@]}"; do note "DRY-RUN: would check $file"; done
    return 0
  fi
  if [[ $kind == dockerfile ]]; then
    if ! have hadolint; then
      unchecked "hadolint is not installed: ${#files[@]} Dockerfile(s) not linted (https://github.com/hadolint/hadolint, or --skip-dockerfile)"
      return 0
    fi
    for file in "${files[@]}"; do lint_dockerfile "$file"; done
  else
    compose_validator
    if ((${#VALIDATOR[@]} == 0)); then
      unchecked "neither docker compose nor docker-compose is installed: ${#files[@]} compose file(s) not validated (or --skip-compose)"
      return 0
    fi
    for file in "${files[@]}"; do validate_compose "$file"; done
  fi
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"
  require jq

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "docker"
  report_set_param path "$ROOT_PATH"
  report_set_param hadolint_config "${HADOLINT_CONFIG:-}"
  report_set_param fail_on "$FAIL_ON"
  report_set_param skip_dockerfile "$SKIP_DOCKERFILE"
  report_set_param skip_compose "$SKIP_COMPOSE"
  dry_run_banner

  [[ -d $ROOT_PATH ]] || fail "path is not a directory: $ROOT_PATH"

  local -a VALIDATOR=()
  if ((SKIP_DOCKERFILE == 0)); then check_kind dockerfile; fi
  if ((SKIP_COMPOSE == 0)); then check_kind compose; fi

  report_set_count files_scanned "$FILES_SCANNED"
  report_set_count files_failed "$FILES_FAILED"
  report_set_count hadolint_errors "${FOUND[error]}"
  report_set_count hadolint_warnings "${FOUND[warning]}"
  report_set_count hadolint_infos "${FOUND[info]}"
  report_set_count hadolint_styles "${FOUND[style]}"
  note "summary: scanned=$FILES_SCANNED failed=$FILES_FAILED not-checked=$UNCHECKED"

  local rc=0 status=success
  if ((UNCHECKED > 0)); then
    rc=2 status=failure
  elif ((FILES_FAILED > 0)); then
    rc=1 status=failure
  elif would_run; then
    status=dry-run
  fi
  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  exit "$rc"
}

main "$@"
