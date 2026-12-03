#!/usr/bin/env bash
#
# Purpose: audit crontabs and flag suspicious entries
# Tags: cron, audit, scheduling, hygiene
# Deps-Required:
# Deps-Optional: crontab
# OS: linux
# Status: held
# Held-Reason: only the first word of a command is judged, so a missing or world-writable script run through an interpreter passes.
#
# Description:
#   Walks the canonical cron locations:
#
#     /etc/crontab
#     /etc/cron.d/*
#     /etc/cron.{hourly,daily,weekly,monthly}/*
#     /var/spool/cron/crontabs/*    (Debian)
#     /var/spool/cron/*             (RHEL)
#
#   …and per-user crontabs (only if invoking as the matching user, or
#   as root). For each line, it checks for well-known antipatterns:
#
#     - Every-minute jobs (`* * * * *` schedule)
#     - Empty MAILTO declaration
#     - Commands given by a relative path, which depend on cron's PATH
#     - World-writable script targets
#     - Output redirection that would silently swallow errors
#     - References to scripts that don't exist or aren't executable
#
#   Fields may be separated by spaces or tabs (crontab(5)). A target's
#   mode is read through a symbolic link, from the link's target.
#
#   Emits a schema-v1 JSON report. Exit 0 when no finding reaches
#   --fail-on, 1 when one does, 2 when a crontab, a cron directory or a
#   target's mode could not be read (the rest is still scanned) or on a
#   usage error.
#
# Examples:
#   sudo cron-doctor.sh
#   cron-doctor.sh --user $USER --fail-on warning
#   cron-doctor.sh --json-report=/var/log/cron-audit.json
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

USER_FILTER=""
SCAN_ROOT=""
FAIL_ON="error"

usage() {
  cat <<USAGE
$SCRIPT_NAME: audit crontabs and flag suspicious entries.

Usage:
  $SCRIPT_NAME [--user USER] [--root DIR] [--fail-on LEVEL] [OPTIONS]

Options:
  --user USER          Only check this user's crontab (uses 'crontab -u USER -l';
                       requires root unless USER == invoker).
  --root DIR           Treat DIR as the filesystem root (good for testing
                       against fixtures; default: /).
  --fail-on LEVEL      error|warning|info (default: error).

Exit status: 0 nothing at --fail-on, 1 a finding at --fail-on or above, 2 something
could not be read (crontab, cron directory, a target's mode) or a usage error.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --fail-on --root --user

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user | --root | --fail-on)
        require_value "$@"
        set_value "$1" "$2"
        shift 2
        ;;
      --user=* | --root=* | --fail-on=*)
        set_value "${1%%=*}" "${1#*=}"
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

set_value() {
  case "$1" in
    --user) USER_FILTER="$2" ;;
    --root) SCAN_ROOT="$2" ;;
    --fail-on) FAIL_ON="${2,,}" ;;
  esac
}

# Counters used as globals across check_line calls.
ERRORS=0
WARNINGS=0
INFOS=0
LINES_CHECKED=0
FILES_CHECKED=0
MAX_RANK=0
# Things that could not be read; any one makes the run's status 2.
UNREADABLE=0

# Bump severity counters and record an error line.
record() {
  local sev="$1" file="$2" lineno="$3" msg="$4"
  case "${sev,,}" in
    error)
      ERRORS=$((ERRORS + 1))
      report_add_error "$file:$lineno [$sev] $msg"
      warn "$file:$lineno [error] $msg"
      ;;
    warning)
      WARNINGS=$((WARNINGS + 1))
      report_add_warning "$file:$lineno [$sev] $msg"
      note "$file:$lineno [warning] $msg"
      ;;
    info)
      INFOS=$((INFOS + 1))
      note "$file:$lineno [info] $msg"
      ;;
  esac
  local rank
  rank="$(severity_rank "$sev")"
  ((MAX_RANK >= rank)) || MAX_RANK=$rank
}

# unreadable MESSAGE: something the scan could not read; the run goes on and ends with 2.
unreadable() {
  UNREADABLE=$((UNREADABLE + 1))
  record_error "$1"
}

# check_line FILE LINENO RAW
# RAW is one full crontab line (no leading whitespace stripping).
check_line() {
  local file="$1" lineno="$2" raw="$3"
  local stripped="${raw#"${raw%%[![:space:]]*}"}"
  # Skip blank lines and comments.
  [[ -z $stripped || $stripped == \#* ]] && return 0

  LINES_CHECKED=$((LINES_CHECKED + 1))

  # Variable assignments (PATH=, MAILTO=, SHELL=): note them and stop. crontab(5) makes
  # the spaces around '=' optional, so "MAILTO = """ is an assignment too.
  if [[ $stripped =~ ^[A-Za-z_][A-Za-z0-9_]*[[:space:]]*= ]]; then
    local env_name="${stripped%%=*}" env_value="${stripped#*=}"
    env_name="${env_name%"${env_name##*[![:space:]]}"}"
    env_value="${env_value#"${env_value%%[![:space:]]*}"}"
    if [[ $env_name == MAILTO && ($env_value == \"\" || $env_value == "''" || -z $env_value) ]]; then
      record warning "$file" "$lineno" "MAILTO is empty: errors will be silently dropped"
    fi
    return 0
  fi

  # Detect schedule field: 5 cron fields OR a @-shortcut, OR (in /etc/crontab
  # style) 6 fields where the 6th is the user.
  local fields schedule_fields=5
  # crontab(5): the fields are separated by spaces or tabs.
  IFS=$' \t' read -r -a fields <<<"$stripped"
  if [[ ${fields[0]} == @* ]]; then
    # crontab(5): one special string stands "instead of the first five fields".
    schedule_fields=1
    # @-shortcut, e.g. @hourly, @reboot.
    if [[ ${fields[0]} == "@reboot" ]]; then
      record info "$file" "$lineno" "@reboot: only fires on system boot"
    fi
  elif [[ ${#fields[@]} -ge 5 ]]; then
    if [[ ${fields[0]} == "*" && ${fields[1]} == "*" && ${fields[2]} == "*" && ${fields[3]} == "*" && ${fields[4]} == "*" ]]; then
      record warning "$file" "$lineno" "every-minute schedule (* * * * *): usually a mistake"
    fi
  else
    record warning "$file" "$lineno" "unparseable line: ${stripped:0:80}"
    return 0
  fi

  # Pick the command portion. For /etc/crontab + /etc/cron.d/*, the field after the
  # schedule is the user; for user crontabs the command follows the schedule.
  local cmd_start=$schedule_fields
  case "$file" in
    */etc/crontab | */etc/cron.d/*) cmd_start=$((schedule_fields + 1)) ;;
  esac
  if ((${#fields[@]} < cmd_start + 1)); then
    return 0
  fi

  local cmd="${fields[*]:cmd_start}"

  # Strip leading whitespace from cmd.
  cmd="${cmd#"${cmd%%[![:space:]]*}"}"

  # Antipattern: command starts with /tmp/ (a world-writable directory).
  if [[ $cmd == /tmp/* ]]; then
    record error "$file" "$lineno" "command in /tmp/: world-writable, hijackable"
  fi

  # Antipattern: > /dev/null 2>&1 with no log path.
  if [[ $cmd == *">/dev/null"*"2>&1"* || $cmd == *"> /dev/null 2>&1"* ]]; then
    record warning "$file" "$lineno" "all output redirected to /dev/null; failures invisible"
  fi

  # Antipattern: relative-path command (no /, but not a builtin).
  local first_token="${cmd%% *}"
  case "$first_token" in
    /*) ;;
    cd | exec | export | echo | true | false | : | "") ;;
    *)
      # Unless it is a VAR=value prefix, warn: relative paths
      # rely on PATH which cron sets very narrowly.
      if [[ $first_token != *=* ]]; then
        record warning "$file" "$lineno" "relative-path command '$first_token': depends on cron's PATH"
      fi
      ;;
  esac

  # With an absolute path, check that it exists and is executable.
  if [[ $first_token == /* ]]; then
    local abs="$first_token"
    if [[ -n $SCAN_ROOT && $SCAN_ROOT != "/" ]]; then
      abs="${SCAN_ROOT%/}$first_token"
    fi
    if [[ ! -e $abs ]]; then
      record error "$file" "$lineno" "command not found on disk: $first_token"
    elif [[ ! -x $abs ]]; then
      record error "$file" "$lineno" "command not executable: $first_token"
    fi

    # World-writable check. file_mode follows a symbolic link: a link's own mode is 777.
    if [[ -e $abs ]]; then
      local perms
      if ! perms="$(file_mode "$abs")"; then
        unreadable "$file:$lineno cannot read the mode of $first_token"
      elif (((8#$perms) & 2)); then
        # The mode is octal: other-write is bit 2 of its last digit.
        record error "$file" "$lineno" "world-writable target: $first_token (mode $perms)"
      fi
    fi
  fi
}

scan_file() {
  local file="$1" lineno=0 line
  if [[ ! -r $file ]]; then
    unreadable "cannot read crontab $file"
    return 0
  fi
  FILES_CHECKED=$((FILES_CHECKED + 1))
  # check_line only reads its arguments; nothing writes to the file being read.
  # shellcheck disable=SC2094
  while IFS= read -r line || [[ -n $line ]]; do
    lineno=$((lineno + 1))
    check_line "$file" "$lineno" "$line"
  done <"$file"
}

# scan_dir DIR: scan every regular file directly in DIR, which must be readable.
scan_dir() {
  local dir="$1" f
  [[ -d $dir ]] || return 0
  if [[ ! -r $dir || ! -x $dir ]]; then
    unreadable "cannot read directory $dir"
    return 0
  fi
  for f in "$dir"/*; do
    [[ ! -f $f ]] || scan_file "$f"
  done
}

scan_default_paths() {
  local root="${SCAN_ROOT:-/}" d e
  local -a listing errors
  root="${root%/}"

  [[ ! -e "$root/etc/crontab" ]] || scan_file "$root/etc/crontab"
  scan_dir "$root/etc/cron.d"
  scan_dir "$root/var/spool/cron/crontabs"
  # RHEL keeps user crontabs directly in /var/spool/cron; Debian keeps its crontabs
  # directory there, which scan_dir passes over as not a regular file.
  scan_dir "$root/var/spool/cron"
  # Drop-in dirs are treated as informational: the individual scripts
  # are not parsed, but their presence is counted.
  for d in cron.hourly cron.daily cron.weekly cron.monthly; do
    [[ -d "$root/etc/$d" ]] || continue
    if ! collect_files listing errors "$root/etc/$d" -mindepth 1 -maxdepth 1 -type f; then
      unreadable "cannot list $root/etc/$d: ${errors[*]-no listing}"
      continue
    fi
    for e in "${errors[@]+"${errors[@]}"}"; do
      unreadable "cannot list $root/etc/$d: $e"
    done
    ((${#listing[@]} == 0)) || note "/etc/$d: ${#listing[@]} drop-in script(s)"
  done
}

scan_user_via_crontab() {
  local user="$1"
  local out="" err_file rc=0
  err_file="$(mktemp)"
  out="$(crontab -u "$user" -l 2>"$err_file")" || rc=$?
  local err
  err="$(<"$err_file")"
  rm -f -- "$err_file"
  if ((rc != 0)); then
    # "no crontab for USER" is an empty crontab; any other failure is not.
    [[ $err == "no crontab for"* ]] || die "crontab -l for $user failed (rc=$rc): $err"
    return 0
  fi
  [[ -z $out ]] && return 0
  FILES_CHECKED=$((FILES_CHECKED + 1))
  local lineno=0 line
  while IFS= read -r line; do
    lineno=$((lineno + 1))
    check_line "user:$user" "$lineno" "$line"
  done <<<"$out"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"
  require_choice --fail-on "$FAIL_ON" error warning info
  # Every path under a root that is missing is missing too, which would read as no crontabs.
  if [[ -n $SCAN_ROOT && ! -d $SCAN_ROOT ]]; then
    [[ -e $SCAN_ROOT ]] || die "--root $SCAN_ROOT does not exist"
    die "--root $SCAN_ROOT is not a directory"
  fi

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "automation"
  report_set_param user "${USER_FILTER:-}"
  report_set_param root "${SCAN_ROOT:-/}"
  report_set_param fail_on "$FAIL_ON"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner

  if [[ -n $USER_FILTER ]]; then
    if would_run; then
      note "DRY-RUN: would run 'crontab -u $USER_FILTER -l'"
    else
      have crontab || die "crontab not installed; cannot scan user crontabs"
      scan_user_via_crontab "$USER_FILTER"
    fi
  else
    scan_default_paths
  fi

  report_set_count files_checked "$FILES_CHECKED"
  report_set_count lines_checked "$LINES_CHECKED"
  report_set_count errors "$ERRORS"
  report_set_count warnings "$WARNINGS"
  report_set_count infos "$INFOS"

  report_set_count unreadable "$UNREADABLE"
  note "summary: files=$FILES_CHECKED lines=$LINES_CHECKED errors=$ERRORS warnings=$WARNINGS infos=$INFOS"
  ((UNREADABLE == 0)) || fail "$UNREADABLE crontab(s), directories or modes could not be read"

  local fail_rank rc=0 status="success"
  fail_rank="$(severity_rank "$FAIL_ON")"
  if ((MAX_RANK >= fail_rank)); then
    rc=1
    status="failure"
  fi

  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  return "$rc"
}

main "$@"
