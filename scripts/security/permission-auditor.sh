#!/usr/bin/env bash
#
# Purpose: read-only filesystem permission audit
# Tags: permissions, audit, suid, world-writable, security
# Deps-Required:
# Deps-Optional:
# OS: linux
# Status: released
#
# Description:
#   Walks --path and reports three classes of permission anomaly:
#
#     1. World-writable files (mode +o+w): anyone with shell access
#        can corrupt them.
#     2. SUID/SGID binaries OUTSIDE the trusted-prefix list (default
#        /usr, /bin, /sbin). Distros legitimately ship suid in those
#        prefixes; finding suid in /home, /opt, /var is suspicious.
#     3. Files owned by a UID or GID the system's user and group
#        databases (find -nouser / -nogroup) do not know: an indicator
#        of a removed user / group whose files weren't cleaned up.
#
#   Every class is a finding (exit 1). A directory find cannot read
#   is reported and the run finishes, then exits 2. Names are read
#   NUL-separated, so any file name is one finding.
#
#   Read-only: no chmod / chown. The output is what to investigate,
#   not what to change.
#
# Examples:
#   permission-auditor.sh --path /home
#   permission-auditor.sh --path /opt --json-report=/tmp/perm.json
#   permission-auditor.sh --path / --max-depth 4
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

ROOT_PATH=""
TRUSTED_PREFIXES=("/usr" "/bin" "/sbin")
MAX_DEPTH=0
MAX_FINDINGS=200
FIND_ERRORS=0
FINDINGS=0
IS_TRUSTED=0
declare -A SEEN_ERRORS=()

# shellcheck disable=SC2317 # called by args_parse_common (lib/bash/args.sh) for --help
# shellcheck disable=SC2329 # args_parse_common calls usage for -h and --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: read-only filesystem permission audit.

Usage:
  $SCRIPT_NAME --path DIR [--max-depth N] [--max-findings N] [OPTIONS]

Options:
  --path DIR             Directory to scan (required).
  --max-depth N          Limit walk depth (default: 0, unlimited).
  --max-findings N       List at most N findings per class (default: 200); every
                         finding is still counted.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Notes:
  Read-only. Reports three classes of anomaly:
    - world-writable files (+o+w)
    - suid/sgid binaries outside /usr, /bin, /sbin
    - files owned by a user or group the system no longer knows
  Exits 1 if any are found, 2 if find could not read part of the tree (the
  rest is still reported).
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --max-depth --max-findings --path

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
      --max-depth)
        require_value "$@"
        MAX_DEPTH="$2"
        shift 2
        ;;
      --max-depth=*)
        MAX_DEPTH="${1#*=}"
        shift
        ;;
      --max-findings)
        require_value "$@"
        MAX_FINDINGS="$2"
        shift 2
        ;;
      --max-findings=*)
        MAX_FINDINGS="${1#*=}"
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  require_integer --max-depth "$MAX_DEPTH"
  require_integer --max-findings "$MAX_FINDINGS"
  # Base 10: both reach (( )) and find, where a leading zero would read as octal.
  MAX_DEPTH=$((10#$MAX_DEPTH)) MAX_FINDINGS=$((10#$MAX_FINDINGS))
  [[ -n $ROOT_PATH ]] || die "--path is required"
  [[ -d $ROOT_PATH ]] || die "path is not a directory: $ROOT_PATH"
  # An absolute path: find reads an argument that starts with '-' as an expression (a
  # directory named -delete would delete), and the trusted prefixes are absolute.
  ROOT_PATH="$(cd -- "$ROOT_PATH" && pwd -P)"
}

# check_trusted PATH: set IS_TRUSTED to 1 if PATH is under one of TRUSTED_PREFIXES, else
# 0. A prefix matches a whole directory: /usr covers /usr/bin/x but not /usrlocal/x.
check_trusted() {
  local prefix
  IS_TRUSTED=0
  for prefix in "${TRUSTED_PREFIXES[@]}"; do
    if [[ $1 == "$prefix"/* ]]; then
      IS_TRUSTED=1
    fi
  done
}

# walk NAME TEST...: fill the array PATHS_NAME with what find matches under ROOT_PATH with
# the TEST expression (files.sh). find(1) "exits with status 0 if all files are processed
# successfully, greater than 0 if errors occur": each error line is reported once across
# the passes, and FIND_ERRORS counts them.
walk() {
  local name="$1" line
  shift
  local -a depth=() errors=()
  ((MAX_DEPTH == 0)) || depth=(-maxdepth "$MAX_DEPTH")
  collect_files "PATHS_$name" errors "$ROOT_PATH" "${depth[@]+"${depth[@]}"}" "$@" ||
    fail "could not list the files under $ROOT_PATH: ${errors[*]-no listing}"
  for line in "${errors[@]+"${errors[@]}"}"; do
    [[ -z ${SEEN_ERRORS[$line]:-} ]] || continue
    SEEN_ERRORS[$line]=1
    FIND_ERRORS=$((FIND_ERRORS + 1))
    warn "could not read: $line"
    report_add_error "$line"
  done
}

# report_class NAME LABEL MESSAGE [untrusted]: log the matches in PATHS_NAME, at most
# MAX_FINDINGS of them, as LABEL lines with MESSAGE in the report; set count NAME. With
# "untrusted", a path under a trusted prefix is dropped.
report_class() {
  local name="$1" label="$2" message="$3" only="${4:-}" path count=0 shown
  local -n paths="PATHS_$name"
  for path in "${paths[@]+"${paths[@]}"}"; do
    if [[ $only == untrusted ]]; then
      check_trusted "$path"
      ((IS_TRUSTED == 0)) || continue
    fi
    count=$((count + 1))
    ((count <= MAX_FINDINGS)) || continue
    printf -v shown '%q' "$path"
    warn "$label $shown"
    report_add_error "$message: $path"
  done
  if ((count > MAX_FINDINGS)); then
    warn "$((count - MAX_FINDINGS)) more $message finding(s) not listed (--max-findings $MAX_FINDINGS)"
  fi
  report_set_count "$name" "$count"
  FINDINGS=$((FINDINGS + count))
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "security"
  report_set_param path "$ROOT_PATH"
  report_set_param max_depth "$MAX_DEPTH"
  report_set_param max_findings "$MAX_FINDINGS"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner

  if would_run; then
    note "DRY-RUN: would walk $ROOT_PATH for permission anomalies"
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    exit 0
  fi

  walk world_writable -type f -perm -o+w
  walk suid_outside_trusted -type f \( -perm -u+s -o -perm -g+s \)
  # find(1): -nouser "No user corresponds to file's numeric user ID"; -nogroup likewise.
  walk orphan_owner \( -nouser -o -nogroup \)

  FINDINGS=0
  report_class world_writable WORLD-WRITABLE "world-writable"
  report_class suid_outside_trusted SUID/SGID-OUTSIDE-TRUSTED \
    "suid/sgid outside trusted prefix" untrusted
  report_class orphan_owner ORPHAN-OWNER "orphaned owner"
  report_set_count find_errors "$FIND_ERRORS"

  local rc=0 status="success"
  if ((FIND_ERRORS > 0)); then
    rc=2
  elif ((FINDINGS > 0)); then
    rc=1
  fi
  ((rc == 0)) || status="failure"
  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  note "summary: $FINDINGS finding(s), $FIND_ERRORS path(s) find could not read"
  exit "$rc"
}

main "$@"
