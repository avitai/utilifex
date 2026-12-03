#!/usr/bin/env bash
#
# Purpose: scan a checkout for leaked secrets via gitleaks or trufflehog
# Tags: secrets, gitleaks, trufflehog, pre-commit, security
# Deps-Required: python3
# Deps-Optional: gitleaks trufflehog
# OS: both
# Status: released
#
# Description:
#   Wraps a secret scanner with sane CI defaults and emits a
#   schema-v1 JSON report. It scans the files under --path (with
#   `gitleaks dir` or `trufflehog filesystem`), not git history.
#
#   Scanner selection (--tool):
#     gitleaks   (pre-commit-friendly; regex pattern matching)
#     trufflehog (CI-friendly; by default it checks each candidate
#                against its provider's API to tell whether it is live)
#     auto       (default: gitleaks if installed, else trufflehog)
#
#   A common split: gitleaks at pre-commit, trufflehog periodically in
#   CI for the credential-verification feature.
#
#   Each finding is printed redacted (rule or detector, file and line,
#   never the secret) and listed in the report's errors; the
#   scanner's own report is deleted at exit. gitleaks runs with
#   --redact=100.
#
#   A scan that did not finish is exit 2, never findings and never
#   clean: a scanner that reports an error (gitleaks and trufflehog
#   both exit 1 for one, even after writing findings), an unknown
#   flag, or a report that cannot be read. The findings it wrote
#   before stopping are still printed.
#
# Examples:
#   secret-scan-pre-commit.sh --path .
#   secret-scan-pre-commit.sh --path . --tool trufflehog --verified-only
#   secret-scan-pre-commit.sh --path . --tool gitleaks \
#       --json-report=/tmp/secrets.json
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

# gitleaks README, "Exit Codes": "0 - no leaks present", "1 - leaks or error
# encountered", "126 - unknown flag"; --exit-code sets the status for leaks, so a status
# of its own tells leaks from an error.
readonly GITLEAKS_LEAKS_STATUS=3
# trufflehog README, "Exit Codes": "0: No errors and no results were found", "1: An error
# was encountered. Sources may not have completed scans", "183: No errors were
# encountered, but results were found. Will only be returned if `--fail` flag is used."
readonly TRUFFLEHOG_RESULTS_STATUS=183

ROOT_PATH="."
TOOL="auto"
VERIFIED_ONLY=0
GITLEAKS_CONFIG=""
SCAN_RC=0
FINDINGS=()
REPORT_READABLE=0

# shellcheck disable=SC2317 # called by args_parse_common (lib/bash/args.sh) for --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: scan for leaked secrets via gitleaks or trufflehog.

Usage:
  $SCRIPT_NAME [--path DIR] [--tool gitleaks|trufflehog|auto]
                [--gitleaks-config PATH] [--verified-only] [OPTIONS]

Options:
  --path DIR              Directory whose files are scanned (default: .).
  --tool NAME             gitleaks|trufflehog|auto (default: auto: gitleaks if
                          installed, else trufflehog).
  --gitleaks-config PATH  Pass to gitleaks --config.
  --verified-only         trufflehog only: report only results its provider check
                          confirmed or could not settle (--results=verified,unknown).
                          trufflehog makes that check, a live API call per
                          candidate, with or without this option.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Notes:
  - Scans files, not git history: for history, run gitleaks git or trufflehog git.
  - Findings are printed redacted: rule, file and line, never the secret.
  - Exit 0 when the scan finished with no finding, 1 when it finished with
    findings, 2 when the scanner is not installed, fails to run, stops
    before the end of the scan, or writes a report that cannot be read.
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --gitleaks-config --path --tool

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
      --tool)
        require_value "$@"
        TOOL="$2"
        shift 2
        ;;
      --tool=*)
        TOOL="${1#*=}"
        shift
        ;;
      --gitleaks-config)
        require_value "$@"
        GITLEAKS_CONFIG="$2"
        shift 2
        ;;
      --gitleaks-config=*)
        GITLEAKS_CONFIG="${1#*=}"
        shift
        ;;
      --verified-only)
        VERIFIED_ONLY=1
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  require_choice --tool "$TOOL" gitleaks trufflehog auto
  [[ -d $ROOT_PATH ]] || die "--path is not a directory: $ROOT_PATH"
  # An absolute path cannot be read as a scanner option.
  ROOT_PATH="$(cd -- "$ROOT_PATH" && pwd -P)"
  if [[ -n $GITLEAKS_CONFIG ]]; then
    [[ -f $GITLEAKS_CONFIG && -r $GITLEAKS_CONFIG ]] ||
      die "--gitleaks-config is not a readable file: $GITLEAKS_CONFIG"
    GITLEAKS_CONFIG="$(cd -- "$(dirname -- "$GITLEAKS_CONFIG")" && pwd -P)/${GITLEAKS_CONFIG##*/}"
  fi
}

# pick_tool: the scanner to run, or "none".
pick_tool() {
  case "$TOOL" in
    gitleaks | trufflehog) printf '%s' "$TOOL" ;;
    *)
      if have gitleaks; then
        printf 'gitleaks'
      elif have trufflehog; then
        printf 'trufflehog'
      else
        printf 'none'
      fi
      ;;
  esac
}

# run_gitleaks OUT ERR: scan into the JSON report OUT; sets SCAN_RC.
run_gitleaks() {
  local args=(dir --no-banner --redact=100 --report-format json --report-path "$1"
    --exit-code "$GITLEAKS_LEAKS_STATUS")
  [[ -z $GITLEAKS_CONFIG ]] || args+=(--config "$GITLEAKS_CONFIG")
  SCAN_RC=0
  gitleaks "${args[@]}" "$ROOT_PATH" </dev/null >"$2" 2>&1 || SCAN_RC=$?
}

# run_trufflehog OUT ERR: scan, one JSON object per result into OUT; sets SCAN_RC.
run_trufflehog() {
  local args=(filesystem --json --no-update --fail --fail-on-scan-errors)
  ((VERIFIED_ONLY == 0)) || args+=("--results=verified,unknown")
  SCAN_RC=0
  trufflehog "${args[@]}" "$ROOT_PATH" </dev/null >"$1" 2>"$2" || SCAN_RC=$?
}

# Reads a scanner's report and prints one redacted line per finding; exits 3 for a
# report it cannot read. gitleaks writes a JSON array (null when empty), so an empty file
# is a report it did not write; trufflehog writes one JSON object per line, nothing when it
# found nothing.
# shellcheck disable=SC2016 # Python source, no shell expansion intended
readonly LIST_FINDINGS_PY='
import json, sys

def text(value):
    return str(value).encode("unicode_escape").decode("ascii")

tool, path = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8") as handle:
        raw = handle.read()
    if tool == "gitleaks":
        if not raw.strip():
            raise ValueError("an empty file, not the JSON array gitleaks writes")
        items = json.loads(raw)
        if items is None:
            items = []
        if not isinstance(items, list):
            raise ValueError("not a JSON array")
        for item in items:
            print(text(item.get("RuleID", "?")), "%s:%s" % (
                text(item.get("File", "?")), text(item.get("StartLine", "?"))))
    else:
        for line in raw.splitlines():
            if not line.strip():
                continue
            item = json.loads(line)
            where = item.get("SourceMetadata", {}).get("Data", {}).get("Filesystem", {})
            state = "verified" if item.get("Verified") else "unverified"
            print(text(item.get("DetectorName", "?")), "%s:%s (%s)" % (
                text(where.get("file", "?")), text(where.get("line", "?")), state))
except (OSError, ValueError, AttributeError) as error:
    print("%s report unreadable: %s" % (tool, error), file=sys.stderr)
    sys.exit(3)
'

# read_findings TOOL OUT: fill FINDINGS from the report, and set REPORT_READABLE to 1, or
# to 0 when the report is missing or cannot be read.
read_findings() {
  local listing="" rc=0
  FINDINGS=()
  REPORT_READABLE=0
  [[ -f $2 ]] || return 0
  listing="$(python3 -I -c "$LIST_FINDINGS_PY" "$1" "$2")" || rc=$?
  ((rc == 0)) || return 0
  [[ -z $listing ]] || mapfile -t FINDINGS <<<"$listing"
  REPORT_READABLE=1
}

# show_findings TOOL: print each finding, redacted, and list it in the report's errors.
show_findings() {
  local f
  for f in "${FINDINGS[@]+"${FINDINGS[@]}"}"; do
    warn "finding: $f"
    report_add_error "$1: $f"
  done
}

# scan_outcome TOOL: "clean", "findings", "unfinished" or "failed" for SCAN_RC.
scan_outcome() {
  case "$1:$SCAN_RC" in
    gitleaks:0 | trufflehog:0) printf 'clean' ;;
    "gitleaks:$GITLEAKS_LEAKS_STATUS" | "trufflehog:$TRUFFLEHOG_RESULTS_STATUS") printf 'findings' ;;
    gitleaks:1 | trufflehog:1) printf 'unfinished' ;;
    *) printf 'failed' ;;
  esac
}

# conclude TOOL OUT ERR: judge the scan and end the run.
conclude() {
  local tool="$1" out="$2" err="$3" outcome message
  outcome="$(scan_outcome "$tool")"
  read_findings "$tool" "$out"
  message="$(<"$err")"
  [[ -z $message ]] || debug "$tool said: $message"
  case "$outcome:$REPORT_READABLE" in
    clean:1)
      ((${#FINDINGS[@]} == 0)) ||
        fail "$tool exited 0 yet reported ${#FINDINGS[@]} finding(s); the result is not trusted"
      report_set_count findings 0
      note "no findings"
      finish 0
      ;;
    findings:1)
      ((${#FINDINGS[@]} > 0)) ||
        fail "$tool exited $SCAN_RC for findings but its report lists none"
      show_findings "$tool"
      report_set_count findings "${#FINDINGS[@]}"
      warn "${#FINDINGS[@]} finding(s)"
      finish 1
      ;;
    unfinished:1)
      show_findings "$tool"
      report_set_count partial_findings "${#FINDINGS[@]}"
      fail "$tool exited $SCAN_RC: the scan did not finish (${#FINDINGS[@]} finding(s) before it stopped): ${message##*$'\n'}"
      ;;
    unfinished:0)
      fail "$tool exited $SCAN_RC: the scan did not finish, and its report could not be read: ${message##*$'\n'}"
      ;;
    failed:*)
      fail "$tool exited $SCAN_RC: the scan did not run: ${message##*$'\n'}"
      ;;
    *)
      fail "$tool exited $SCAN_RC and its report could not be read; the scan did not complete"
      ;;
  esac
}

# finish RC: write the report and exit RC (0 clean, 1 findings).
finish() {
  local status="success"
  (($1 == 0)) || status="failure"
  report_finalize "$status" "$1"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  exit "$1"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "security"
  report_set_param path "$ROOT_PATH"
  report_set_param tool_requested "$TOOL"
  report_set_param verified_only "$VERIFIED_ONLY"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner

  local picked
  picked="$(pick_tool)"
  report_set_param tool "$picked"

  if would_run; then
    note "DRY-RUN: would run $picked against $ROOT_PATH"
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    exit 0
  fi

  [[ $picked != none ]] ||
    fail "neither gitleaks nor trufflehog installed; install gitleaks (https://github.com/gitleaks/gitleaks) or trufflehog (https://github.com/trufflesecurity/trufflehog)"
  have "$picked" || fail "$picked is not installed"
  have python3 || fail "python3 is not installed: it reads the scanner's report"
  [[ $picked == gitleaks || -z $GITLEAKS_CONFIG ]] ||
    warn "--gitleaks-config does not apply to trufflehog; ignored"
  [[ $picked == trufflehog || $VERIFIED_ONLY == 0 ]] ||
    warn "--verified-only does not apply to gitleaks; ignored"

  local work
  work="$(mktemp -d)"
  cleanup_push rm -rf -- "$work"

  note "running $picked on $ROOT_PATH..."
  case "$picked" in
    gitleaks) run_gitleaks "$work/findings" "$work/stderr" ;;
    *) run_trufflehog "$work/findings" "$work/stderr" ;;
  esac
  conclude "$picked" "$work/findings" "$work/stderr"
}

main "$@"
