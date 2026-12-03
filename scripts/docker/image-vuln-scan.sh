#!/usr/bin/env bash
#
# Purpose: scan a container image or directory for known vulnerabilities with trivy or grype
# Tags: docker, security, cve, scan, trivy, grype
# Deps-Required: jq
# Deps-Optional: trivy grype timeout gtimeout
# OS: both
# Status: released
#
# Description:
#   Runs a vulnerability scan of a container image (or, with --target fs, a directory), counts
#   the findings by severity from the scanner's JSON, and exits 1 when any finding is at or
#   above --fail-on.
#
#   Picks the scanner automatically: trivy if installed, grype otherwise. trivy runs with
#   `--scanners vuln`, so its default secret scanning is off and only vulnerabilities are
#   counted (`Results[].Vulnerabilities[].Severity`). grype's findings are `matches[]`, each
#   counted once by `matches[].vulnerability.severity`; its `relatedVulnerabilities` are the
#   same finding under other identifiers and are not counted again. --ignore-unfixed becomes
#   trivy's --ignore-unfixed and grype's --only-fixed.
#
#   Severities counted: critical, high, medium, low, negligible (grype), unknown. A severity
#   outside that list, output that is not exactly one JSON document of the scanner's report
#   (empty output included, even with exit 0), a scanner that exits non-zero, and a scan stopped
#   by --timeout are exit 2: the scan did not produce a result.
#
#   --timeout runs the scanner under timeout(1), or gtimeout where GNU coreutils installs it
#   under that name (macOS with Homebrew); trivy also gets its own --timeout. With neither
#   installed a warning says so, and only trivy's own --timeout bounds the scan: grype then runs
#   without a bound.
#
#   Exit status: 0 no finding at or above --fail-on; 1 at least one; 2 the scan could not be
#   done or an argument is wrong.
#
# Examples:
#   image-vuln-scan.sh ghcr.io/myorg/api:v1.2.3
#   image-vuln-scan.sh nginx:1.25 --fail-on high
#   image-vuln-scan.sh nginx:1.25 --scanner grype --json-report=/tmp/scan.json
#   image-vuln-scan.sh . --target fs --fail-on critical
#   image-vuln-scan.sh nginx:1.25 --dry-run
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

TARGET=""
TARGET_KIND="image"
SCANNER="auto"
FAIL_ON="critical"
IGNORE_UNFIXED=0
SCAN_TIMEOUT=300
SEVERITIES=(critical high medium low negligible unknown)

# shellcheck disable=SC2317 # called by args_parse_common for -h and --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: scan a container image for known vulnerabilities (trivy or grype).

Usage:
  $SCRIPT_NAME [OPTIONS] [--scanner trivy|grype|auto] [--target image|fs]
                      [--fail-on LEVEL] [--ignore-unfixed] [--timeout SECONDS] TARGET

Required:
  TARGET                     Image ref (e.g. nginx:1.25), or a directory with --target fs.

Options:
  --scanner NAME             trivy|grype|auto (default: auto: trivy if installed, else grype).
  --target KIND              image|fs (default: image).
  --fail-on LEVEL            critical|high|medium|low|negligible|unknown, any case
                             (default: critical). Exit 1 if a finding is at or above it.
  --ignore-unfixed           Drop findings with no fixed version (trivy --ignore-unfixed,
                             grype --only-fixed).
  --timeout SECONDS          Stop the scanner after this long (default: 300); exit 2.
                             Needs timeout(1) or gtimeout; without either only trivy's
                             own --timeout applies (a warning says so).

Exit status: 0 nothing at or above --fail-on; 1 something is; 2 the scan did not complete
(empty output, or anything but one JSON report, is a scan that did not complete).

Universal options, anywhere before --, before or after TARGET
(\`$SCRIPT_NAME nginx:1.25 --dry-run\`):
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --fail-on --scanner --target --timeout

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    # --name=value is the same as --name value.
    if [[ $1 == --*=* ]]; then set -- "${1%%=*}" "${1#*=}" "${@:2}"; fi
    case "$1" in
      --scanner)
        require_value "$@"
        require_choice "$1" "$2" trivy grype auto
        SCANNER="$2"
        shift 2
        ;;
      --target)
        require_value "$@"
        require_choice "$1" "$2" image fs
        TARGET_KIND="$2"
        shift 2
        ;;
      --fail-on)
        require_value "$@"
        FAIL_ON="${2,,}"
        require_choice "$1" "$FAIL_ON" "${SEVERITIES[@]}"
        shift 2
        ;;
      --ignore-unfixed)
        IGNORE_UNFIXED=1
        shift
        ;;
      --timeout)
        require_value "$@"
        require_integer --timeout "$2" 1
        SCAN_TIMEOUT="$((10#$2))"
        shift 2
        ;;
      --)
        shift
        set_target "$@"
        break
        ;;
      -*) die "unknown argument: $1 (see --help)" ;;
      *)
        set_target "$1"
        shift
        ;;
    esac
  done
  [[ -n $TARGET ]] || die "TARGET is required (image ref or filesystem path)"
}

# set_target VALUE...: the one positional argument.
set_target() {
  (($# <= 1)) || die "unexpected argument: $2"
  (($# == 0)) && return 0
  [[ -z $TARGET ]] || die "unexpected argument: $1 (TARGET is already $TARGET)"
  TARGET="$1"
}

# pick_scanner: resolve auto; prints none when neither scanner is installed.
pick_scanner() {
  if [[ $SCANNER != auto ]]; then
    printf '%s' "$SCANNER"
  elif have trivy; then
    printf 'trivy'
  elif have grype; then
    printf 'grype'
  else
    printf 'none'
  fi
}

# scanner_command SCANNER: the scan as an argument list in SCAN_CMD.
scanner_command() {
  if [[ $1 == trivy ]]; then
    SCAN_CMD=(trivy "$TARGET_KIND" --format json --quiet --scanners vuln --timeout "${SCAN_TIMEOUT}s")
    if ((IGNORE_UNFIXED)); then SCAN_CMD+=(--ignore-unfixed); fi
    SCAN_CMD+=(-- "$TARGET")
  else
    SCAN_CMD=(grype -o json)
    if ((IGNORE_UNFIXED)); then SCAN_CMD+=(--only-fixed); fi
    local source="$TARGET"
    if [[ $TARGET_KIND == fs ]]; then source="dir:$TARGET"; fi
    SCAN_CMD+=(-- "$source")
  fi
}

# severity_program SCANNER: the jq program, run with --slurp, that prints the number of
# findings, then every finding's severity, lowercase, one per line, and fails (saying why) on
# output that is not exactly one JSON document of the scanner's report. Slurped, empty output is
# [], which no other test sees: jq reads no value from it and would print nothing, as for a clean
# scan. The number comes first so that a jq printing nothing is not read as no finding.
severity_program() {
  local program
  program='if length != 1 then error("expected one JSON document, got \(length)") else .[0] end | '
  if [[ $1 == trivy ]]; then
    program+='if type == "object" and has("SchemaVersion")
      then [.Results[]?.Vulnerabilities[]?.Severity] else error("not a trivy JSON report") end'
  else
    program+='if type == "object" and (.matches | type) == "array"
      then [.matches[].vulnerability.severity] else error("not a grype JSON report") end'
  fi
  printf '%s | map(ascii_downcase) | (length, .[])' "$program"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"
  require jq

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "docker"
  report_set_param target "$TARGET"
  report_set_param target_kind "$TARGET_KIND"
  report_set_param fail_on "$FAIL_ON"
  report_set_param ignore_unfixed "$IGNORE_UNFIXED"
  report_set_param scan_timeout "$SCAN_TIMEOUT"

  local scanner
  scanner="$(pick_scanner)"
  report_set_param scanner "$scanner"
  if would_run; then
    note "DRY-RUN: would run $scanner on $TARGET (timeout ${SCAN_TIMEOUT}s)"
    report_finalize dry-run 0
    if [[ -n $JSON_REPORT_PATH ]]; then report_emit "$JSON_REPORT_PATH"; fi
    return 0
  fi
  if [[ $scanner == none ]]; then
    fail "no scanner installed (need trivy or grype); see https://trivy.dev or https://github.com/anchore/grype"
  fi
  have "$scanner" || fail "--scanner $scanner: $scanner is not installed"

  local -a SCAN_CMD
  scanner_command "$scanner"
  local timeout_cmd=""
  # timeout(1), or gtimeout where Homebrew's coreutils installed it (portable.sh); none is a
  # state the warning below names.
  timeout_cmd="$(timeout_command)" || timeout_cmd=""
  if [[ -n $timeout_cmd ]]; then
    SCAN_CMD=("$timeout_cmd" --signal=TERM --kill-after=10 "$SCAN_TIMEOUT" "${SCAN_CMD[@]}")
  else
    warn "neither timeout nor gtimeout is installed: --timeout applies only to trivy's own --timeout"
  fi
  local scan_out
  scan_out="$(mktemp)" || fail "cannot create a temporary file"
  cleanup_push rm -f -- "$scan_out"

  note "running $scanner on $TARGET ($TARGET_KIND)"
  local rc=0
  "${SCAN_CMD[@]}" >"$scan_out" || rc=$? # mapped below
  # GNU timeout: 124 when it stopped the command, 137 when it had to KILL it (timeout --help).
  if ((rc == 124 || rc == 137)); then
    fail "$scanner timed out after ${SCAN_TIMEOUT}s (exit $rc)"
  fi
  ((rc == 0)) || fail "$scanner failed (exit $rc); no result"

  local program found
  program="$(severity_program "$scanner")"
  [[ -s $scan_out ]] || fail "$scanner exited 0 and printed nothing; no result"
  found="$(jq -r --slurp "$program" "$scan_out")" ||
    fail "could not read $scanner's output as its JSON report"
  local -A count=()
  local sev total="${found%%$'\n'*}" seen=0
  is_integer "$total" || fail "jq printed no number of findings for $scanner's report: '$total'"
  for sev in "${SEVERITIES[@]}"; do count[$sev]=0; done
  if [[ $found == *$'\n'* ]]; then
    while IFS= read -r sev; do
      case "$sev" in
        critical | high | medium | low | negligible | unknown) count[$sev]=$((count[$sev] + 1)) ;;
        *) fail "$scanner reported a severity this script does not know: \"$sev\"" ;;
      esac
      seen=$((seen + 1))
    done <<<"${found#*$'\n'}"
  fi
  ((seen == 10#$total)) ||
    fail "jq counted $total finding(s) in $scanner's report but printed $seen severities"

  local fail_rank max_rank=0 rank summary=""
  fail_rank="$(severity_rank "$FAIL_ON")"
  for sev in "${SEVERITIES[@]}"; do
    report_set_count "$sev" "${count[$sev]}"
    summary+=" $sev=${count[$sev]}"
    ((count[$sev] > 0)) || continue
    rank="$(severity_rank "$sev")"
    ((rank <= max_rank)) || max_rank="$rank"
  done
  note "findings:$summary"

  if ((max_rank >= fail_rank)); then
    warn "findings at or above $FAIL_ON"
    report_add_error "findings at or above $FAIL_ON"
    report_finalize failure 1
    if [[ -n $JSON_REPORT_PATH ]]; then report_emit "$JSON_REPORT_PATH"; fi
    exit 1
  fi
  report_finalize success 0
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
}

main "$@"
